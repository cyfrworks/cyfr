// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package shell

import "html/template"

// style is the pages' style on a box's screen (Config.Style), allowed by its
// hash: large touch targets for a seven-inch screen and its on-screen
// keyboard.
const style = `body{background:#0b1418;color:#e8f1f2;font:1.25rem system-ui,sans-serif;margin:0;display:grid;grid-template-columns:minmax(0,1fr);place-items:center;min-height:90vh}
main{max-width:37rem;width:100%;box-sizing:border-box;padding:1.5rem}h1{font-size:1.6rem;color:#7fd6d0}
input{font-size:1.5rem;padding:.5rem;width:100%;box-sizing:border-box;margin:.25rem 0 .75rem}.box input{width:auto;margin:0 .5rem 0 0}
.terms{font-size:1rem;white-space:pre-wrap;max-height:40vh;overflow:auto;background:#162229;padding:.6rem}
button,a.button{font-size:1.3rem;padding:.7rem 1.4rem;margin:.3rem .3rem .3rem 0;border-radius:.4rem;border:0;background:#2a9d8f;color:#fff}
a.button{display:inline-block;text-decoration:none}button.quiet,a.quiet{background:#33444a}.at{display:flex;align-items:baseline;gap:.4rem;font-size:1.5rem}.notice{background:#3b2a12;padding:.6rem;border-radius:.4rem}
.warn{color:#ffb4a2}.code{font:1.1rem monospace;word-break:break-all;background:#162229;padding:.6rem}
.qr svg{width:16rem;height:16rem}dl{display:grid;grid-template-columns:minmax(5rem,auto) minmax(0,1fr);gap:.3rem 1rem;font-size:1.05rem}dt{color:#9fb3b8}dd{margin:0;overflow-wrap:anywhere}
a{color:#7fd6d0}.decide{position:sticky;bottom:0;background:#0b1418;padding:.3rem 0}
@media print{body{background:#fff;color:#000}button,form,.notice,.warn{display:none}}`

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
var pages = template.Must(template.New("page").Parse(`<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
{{if or .Waiting .Unwatched .Unreached}}<meta http-equiv="refresh" content="{{if .Silent}}15{{else}}2{{end}};url=/">{{end}}
{{if .Reread}}<meta http-equiv="refresh" content="{{.Reread}}">{{end}}
<title>CYFR</title><style>{{.Style}}</style>
<main{{if .Proof}} data-proof="{{.Proof}}"{{end}}{{if .To}} data-to="{{.To}}"{{end}}>
{{if .Notice}}<p class="notice" role="status">{{.Notice}}</p>{{end}}
{{if .Unwatched}}
<h1>CYFR cannot be unlocked now</h1>
<p id="unwatched" role="alert">{{.Unwatched}}</p>
{{else if .Lasting}}
<h1>CYFR cannot be reached from here</h1>
<p>{{.Lasting}}</p>
{{else if .Unreached}}
<h1>CYFR could not be reached</h1>
<p>This device is locked and CYFR does not answer. Check that it is running: once it answers, this page asks for the {{if .Digits}}PIN{{else}}passphrase{{end}} again.</p>
{{if .Silent}}<h1>If it is running, let this computer in again</h1>
<p>A CYFR restored from a backup answers only the computers it has let in since. On a device already in that CYFR, open <b>Devices</b>, then scan this code or paste the request below. A device that can only type takes the code.</p>
<div class="qr">{{.QR}}</div>
<p class="code" id="request">{{.Request}}</p>
<button id="copy" type="button" class="quiet">Copy</button><script>{{.Copy}}</script>
<dl><dt>Code</dt><dd>{{.RequestCode}}</dd><dt>Check</dt><dd>{{.RequestCheck}}</dd></dl>
<p>Allow it there only if that device shows the same check.</p>{{end}}
{{else if .Waiting}}
<h1>CYFR is starting</h1>
<p>This device opens CYFR once it answers. If it does not, run <code>cyfr up</code>; Ctrl+Alt+F2 opens a terminal.</p>
{{else if eq .Answer "answered"}}
<h1>Done</h1><p>This window closes by itself.</p><script>{{.Close}}</script>
{{else if eq .Answer "ended"}}
<h1>Add a passkey to your account</h1>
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
<p>Add this device to your account instead, then approve it on another device of yours.</p>
<p><a class="button quiet" href="/?way=phone">Add this device to my account</a></p>
{{else if eq .Page "enroll"}}
<h1>Add this device to your account</h1>
<p>On another device of yours, scan this code or open the address below. Approve only if that device shows <b>{{.Code}}</b> at the account service <b>{{.Service}}</b>.</p>
<div class="qr">{{.QR}}</div>
<p class="code">{{.AddURL}}</p>
<form method="post" action="/enroll">{{template "proof"}}<label>Your @name<span class="at">@<input name="name" autocomplete="off" autocapitalize="none" spellcheck="false" required title=""></span></label><button>I approved it</button></form>
{{if not .SignIn}}<h1>No @name yet?</h1>
<p><a class="button quiet" href="/?way=new">Get your @name</a></p>{{end}}
{{else if eq .Page "recovery"}}
<h1>Your recovery code</h1>
<p>If you ever lose your devices, this code brings your account @{{.Name}} back. Keep it off this device: scan it, or print it.</p>
{{if .RecoveryCode}}<div class="qr">{{.QR}}</div>
<p class="code">{{.RecoveryCode}}</p>
<button id="print" type="button" class="quiet">Print</button><script>{{.Print}}</script>
{{else}}<p>The code shows only on the page the {{if .Digits}}PIN{{else}}passphrase{{end}} was typed on.</p>
{{if .Reveal}}<form id="reveal" method="post" action="/recovery">{{template "proof"}}</form>{{end}}{{end}}
<form method="post" action="/saved">{{template "proof"}}<button autofocus>I saved it</button></form>
{{else if eq .Page "account"}}
<h1>Finish getting your @name</h1>
<p>Nothing is lost: try again.</p>
<form method="post" action="/saved">{{template "proof"}}{{if .Accept}}{{template "terms" .}}{{end}}<button autofocus>Try again</button></form>
{{else if eq .Page "resume"}}
<h1>Finish getting your @name</h1>
<p>This device began getting you @{{.Name}}. Type its recovery code to finish.</p>
<form method="post" action="/resume">{{template "proof"}}<label>Recovery code<input name="code" type="password" autocomplete="off" autofocus required title=""></label><button>Finish</button></form>
{{else if eq .Page "locked"}}
<h1>{{if .SignIn}}Unlock CYFR{{if .Name}} as @{{.Name}}{{end}}{{else}}CYFR is locked{{end}}</h1>
<form id="unlock" method="post" action="/unlock">{{template "proof"}}
{{if not .Store}}{{template "typed" .}}{{end}}
<button{{if .Store}} autofocus{{end}}>Unlock</button></form>
{{if .Store}}{{else if .SignIn}}<p>Lost the {{if .Digits}}PIN{{else}}passphrase{{end}}? Nobody can bring it back. {{if .SignIn.Leave}}Sign out{{else}}Sign in another way{{end}}, then use your recovery code.</p>
{{else}}<p>Lost the {{if .Digits}}PIN{{else}}passphrase{{end}}? Nobody can bring it back. Remove this device's key from your account at {{.Service}}/account/devices, or with your recovery code at {{.Service}}/account/recover.</p>
{{range .Warn}}<p class="warn">{{.}}</p>{{end}}{{end}}<script>{{.Unlocking}}</script>
{{else if eq .Page "name"}}
<h1>What should we call you?</h1>
<form method="post" action="/name">{{template "proof"}}{{template "call me" .}}
<button>That's me</button></form>
{{else if and (eq .Page "confirm") (not .Confirm)}}
<h1>A confirmation is open</h1>
<p>It is shown in the window that asked for it.</p>
{{else if eq .Page "confirm"}}
<h1>Confirm on this device</h1>
<p><b>{{.Confirm.Question}}</b></p>
<dl>{{range .Fields}}<dt>{{index . 0}}</dt><dd>{{index . 1}}</dd>{{end}}</dl>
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
<p>A browser asks to add a passkey to your account. Approve it only if that browser shows this same code:</p>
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
{{else if or (ne .Page "setup") .Way}}<form method="post" action="/back">{{template "proof"}}<button class="link">Sign in another way</button></form>{{end}}{{else if .Way}}<p><a href="/">Go back</a></p>{{end}}
</main>{{if .SignIn}}<p class="foot"><a href="/rail/update">Update CYFR</a></p>{{end}}<script>{{.Keep}}</script></html>
{{define "passphrase"}}{{if .Store}}
{{else if .Passphrase}}<p>This device has no chip it can use to keep a short PIN safe, so it uses this passphrase. Write it down now: this device shows it this once, and only the passphrase it showed last works.</p>
<p class="code">{{.Passphrase}}</p>
{{else if not .Digits}}{{if .Drawn}}<p>Type the passphrase this device showed you. If you did not write it down, show a new one: the one shown before stops working.</p>
{{else}}<p>This device has no chip it can use to keep a short PIN safe, so it uses a passphrase, which this device shows once. Have something to write it down on.</p>{{end}}
<form method="post" action="/passphrase">{{template "proof"}}{{template "way" .}}<button{{if not .Drawn}} autofocus{{else if .SignIn}} class="quiet"{{end}}>Show {{if .Drawn}}a new{{else}}the{{end}} passphrase</button></form>
{{end}}{{end}}
{{define "way"}}{{if .Way}}<input type="hidden" name="way" value="{{.Way}}">{{end}}{{if .Named}}<input type="hidden" name="name" value="{{.Name}}">{{if .Accepted}}<input type="hidden" name="accept" value="yes">{{end}}{{end}}{{end}}
{{define "way in"}}{{if and (eq .Way "new") (not .Named)}}
<h1>What should we call you?</h1>
<form method="post" action="{{if eq .Page "enroll"}}/create{{else}}/setup{{end}}">{{template "proof"}}{{template "way" .}}
{{template "call me" .}}
{{template "terms" .}}
<button>That's me</button></form>
{{else if eq .Way "new"}}
<h1>Hello, @{{.Name}}</h1>
{{if eq .Page "enroll"}}<form method="post" action="/create">{{template "proof"}}{{template "way" .}}
{{template "typed" .}}
<button>Go on</button></form>
{{else}}<p>One more thing: {{if .SignIn}}how this computer keeps you signed in. CYFR asks for this each time it starts.{{else}}what unlocks this device. CYFR asks for this each time.{{end}}</p>
{{template "passphrase" .}}
{{if or .Digits .Drawn}}<form method="post" action="/setup">{{template "proof"}}{{template "way" .}}
{{template "secret" .}}
<button>Go on</button></form>{{end}}{{end}}
{{else if eq .Way "return"}}
<h1>Sign in as @{{.Name}}</h1>
<form method="post" action="/return">{{template "proof"}}<input type="hidden" name="name" value="{{.Name}}">
{{if not .Store}}{{template "typed" .}}{{end}}
<button{{if .Store}} autofocus{{end}}>Sign in</button></form>
{{if not .Store}}<p>Lost the {{if .Digits}}PIN{{else}}passphrase{{end}}? Nobody can bring it back. Sign in another way, with your recovery code.</p>{{end}}
{{else}}
<h1>{{if not .SignIn}}Add this device to your account{{else if eq .Way "phone"}}Approve on your phone{{else if eq .Way "recovery"}}Use your recovery code{{else}}Sign in with your passkey{{end}}</h1>
<p>First, {{if .SignIn}}how this computer keeps you signed in: CYFR asks for this each time it starts.{{else}}what unlocks this device: CYFR asks for this each time.{{end}}</p>
{{template "passphrase" .}}
{{if or .Digits .Drawn}}<form method="post" action="{{if eq .Way "phone"}}/make{{else}}/window{{end}}">{{template "proof"}}{{template "way" .}}
{{template "secret" .}}
<button>Go on</button>
</form>{{end}}
{{end}}{{end}}
{{define "signin"}}
<img class="mark" src="{{.SignIn.Mark}}" alt="" width="56" height="56">
<h1>Sign in to CYFR</h1>
<p class="lead">You sign in here once. Every CYFR you join opens with it.</p>
{{$kept := call .SignIn.Kept}}{{if $kept}}<form method="post" action="/return">{{template "proof"}}
<label>Signed in on this computer before? Your @name<span class="at">@{{template "name" ""}}</span></label>
<button>Sign in</button></form>
<p class="or">Or</p>{{end}}
<div class="choices">{{if .SignIn.Passkeys}}{{if .Store}}<form method="post" action="/window">{{template "proof"}}<button name="way" value="passkey"{{if $kept}} class="quiet"{{else}} autofocus{{end}}>Sign in with your passkey</button></form>{{else}}<a class="button{{if $kept}} quiet{{end}}" href="/?way=passkey">Sign in with your passkey</a>{{end}}{{end}}
<a class="button{{if or .SignIn.Passkeys $kept}} quiet{{end}}" href="/?way=new">Get your @name</a>
{{if not .SignIn.Passkeys}}<a class="button quiet" href="/?way=phone">Approve on your phone</a>{{end}}
{{if .Store}}<form method="post" action="/window">{{template "proof"}}<button name="way" value="recovery" class="quiet">Use your recovery code</button></form>{{else}}<a class="button quiet" href="/?way=recovery">Use your recovery code</a>{{end}}</div>
{{end}}
{{define "secret"}}{{if .Digits}}
<label>Choose a six-digit PIN<input name="secret" type="password" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" autocomplete="off" autofocus required title=""></label>
<label>The same PIN again<input name="again" type="password" inputmode="numeric" pattern="[0-9]{6}" maxlength="6" autocomplete="off" required title=""></label>
<p>The chip in this device keeps your PIN; it allows eight wrong tries, then one every ten minutes.</p>
{{else}}
<label>The passphrase<input name="secret" type="password" autocomplete="off"{{if or .SignIn (not .Passphrase)}} autofocus{{end}} required title=""></label>
<label>The passphrase again<input name="again" type="password" autocomplete="off" required title=""></label>
{{end}}{{end}}
{{define "again"}}<label>{{if .Digits}}PIN{{else}}Passphrase{{end}}, again<input name="secret" type="password" {{if .Digits}}inputmode="numeric" maxlength="6"{{end}} autocomplete="off" autofocus></label>{{end}}
{{define "name"}}<input name="name" value="{{.}}" aria-label="Your @name" autocomplete="off" autocapitalize="none" spellcheck="false" autofocus required title="">{{end}}
{{define "call me"}}<label><span class="at">@{{template "name" .Name}}</span>One name for every CYFR. It's yours for life.</label>{{end}}
{{define "proof"}}<input type="hidden" name="proof">{{end}}
{{define "typed"}}<label>{{if .Digits}}PIN{{else}}Passphrase{{end}}<input name="secret" type="password" {{if .Digits}}inputmode="numeric" maxlength="6"{{end}} autocomplete="off" autofocus required title=""></label>{{end}}
{{define "terms"}}{{if .Terms}}<label class="box"><input type="checkbox" name="accept" value="yes" required title="">I accept the terms</label>
{{if .TermsText}}<details><summary>{{.TermsTitle}}</summary><p class="terms">{{.TermsText}}</p></details>{{else}}<p>The terms are at <span class="code">{{if .Links}}<a href="{{.Terms}}" target="_blank" rel="noopener">{{.Terms}}</a>{{else}}{{.Terms}}{{end}}</span></p>{{end}}{{end}}{{end}}`))
