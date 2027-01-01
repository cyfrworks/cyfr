; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; The app shows its pages by Microsoft Edge WebView2. Windows 11 has it, and so
; has nearly every Windows 10. Where it is missing the installer changes nothing:
; it says so, opens Microsoft's own page for it, and waits until it is there.
; CYFR passes nothing of it on, and whoever gets it has it on Microsoft's terms.
; A silent installation, which can ask nobody, says so and ends with 3, as one
; does whose person gives up.
;
; An update asks nothing: it is the app itself that starts it.
Var WebView
!define WEBVIEW_PAGE "https://developer.microsoft.com/microsoft-edge/webview2/consumer/"
!define WEBVIEW_MISSING "${PRODUCTNAME} needs Microsoft Edge WebView2, which this computer doesn't have."

; Its version is empty or 0.0.0.0 where it is not there: everybody's, or else
; this person's own.
!macro FindsWebView
  !define /redef WEBVIEW_KEY "Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"
  ReadRegStr $WebView HKLM "SOFTWARE\WOW6432Node\${WEBVIEW_KEY}" "pv"
  ${If} $WebView == ""
  ${OrIf} $WebView == "0.0.0.0"
    ReadRegStr $WebView HKCU "SOFTWARE\${WEBVIEW_KEY}" "pv"
  ${EndIf}
  ${If} $WebView == "0.0.0.0"
    StrCpy $WebView ""
  ${EndIf}
!macroend

Function NeedsWebView
  ${If} $UpdateMode = 1
    Return
  ${EndIf}
  !insertmacro FindsWebView
  ${If} $WebView != ""
    Return
  ${EndIf}
  ${If} ${Silent}
    !insertmacro WriteErrorToConsole "${WEBVIEW_MISSING} ${WEBVIEW_PAGE}$\n"
    Call GoesWithoutWebView
  ${EndIf}
  ${If} ${Cmd} `MessageBox MB_OKCANCEL|MB_ICONINFORMATION "${WEBVIEW_MISSING}$\r$\n$\r$\nPress OK to get it from Microsoft's page." IDCANCEL`
    Call GoesWithoutWebView
  ${EndIf}
  ExecShell "open" "${WEBVIEW_PAGE}"
  ${Do}
    ${If} ${Cmd} `MessageBox MB_RETRYCANCEL|MB_ICONINFORMATION "Install WebView2 from Microsoft's page, then press Retry.$\r$\n$\r$\n${WEBVIEW_PAGE}" IDCANCEL`
      Call GoesWithoutWebView
    ${EndIf}
    !insertmacro FindsWebView
  ${LoopWhile} $WebView == ""
FunctionEnd

Function GoesWithoutWebView
  SetErrorLevel 3
  Quit
FunctionEnd

; Whoever installs without pages passes no first one: this section comes before
; any other of the installer's.
Section
  Call NeedsWebView
SectionEnd
