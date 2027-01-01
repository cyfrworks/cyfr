; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; The app shows its pages by Microsoft Edge WebView2. Windows 11 has it, and so
; has nearly every Windows 10. Where it is missing the installer changes nothing:
; it says so, opens Microsoft's own page for it, and waits until it is there.
; CYFR passes nothing of it on, and whoever gets it has it on Microsoft's terms.
; A silent installation, which can ask nobody, says so and ends with 3, as one
; does whose person gives up. By /NOWEBVIEW CYFR is installed all the same.
;
; An update asks nothing: it is the app itself that starts it.
Var WebView
!define WEBVIEW_PAGE "https://developer.microsoft.com/microsoft-edge/webview2/consumer/"
!define WEBVIEW_MISSING "${PRODUCTNAME} needs Microsoft Edge WebView2, which this computer doesn't have."

; It is there by its version, everybody's or this person's own, which is empty or
; 0.0.0.0 where it is not. Or a company has said which one its programs take, as
; the app itself looks for it: for every program, or for this one by either name.
!macro FindsWebView
  !insertmacro AsksForWebView ReadEnvStr '"WEBVIEW2_BROWSER_EXECUTABLE_FOLDER"'
  !insertmacro AsksPolicyForWebView HKLM
  !insertmacro AsksPolicyForWebView HKCU
  !define /redef WEBVIEW_KEY "Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"
  !insertmacro AsksForWebView ReadRegStr 'HKLM "SOFTWARE\WOW6432Node\${WEBVIEW_KEY}" "pv"'
  !insertmacro AsksForWebView ReadRegStr 'HKCU "SOFTWARE\${WEBVIEW_KEY}" "pv"'
!macroend
!macro AsksPolicyForWebView root
  !define /redef WEBVIEW_POLICY "SOFTWARE\Policies\Microsoft\Edge\WebView2\BrowserExecutableFolder"
  !insertmacro AsksForWebView ReadRegStr '${root} "${WEBVIEW_POLICY}" "${BUNDLEID}"'
  !insertmacro AsksForWebView ReadRegStr '${root} "${WEBVIEW_POLICY}" "${MAINBINARYNAME}.exe"'
  !insertmacro AsksForWebView ReadRegStr '${root} "${WEBVIEW_POLICY}" "*"'
!macroend
!macro AsksForWebView reads of
  ${If} $WebView == ""
    ${reads} $WebView ${of}
    ${If} $WebView == "0.0.0.0"
      StrCpy $WebView ""
    ${EndIf}
  ${EndIf}
!macroend

Function NeedsWebView
  ${If} $UpdateMode = 1
    Return
  ${EndIf}
  ClearErrors
  ${GetOptions} $InstallerArgs "/NOWEBVIEW" $WebView
  ${IfNot} ${Errors}
    Return
  ${EndIf}
  StrCpy $WebView ""
  !insertmacro FindsWebView
  ${If} $WebView != ""
    Return
  ${EndIf}
  ${If} ${Silent}
    !insertmacro WriteErrorToConsole "${WEBVIEW_MISSING} ${WEBVIEW_PAGE}$\nTo install ${PRODUCTNAME} all the same, add /NOWEBVIEW.$\n"
    Call GoesWithoutWebView
  ${EndIf}
  ; Without pages it is not shown yet, and the boxes would be in no taskbar.
  ShowWindow $HWNDPARENT ${SW_SHOW}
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

; Without pages there is no first one to leave, and the one that may remove an
; older CYFR does so unseen.
Function NeedsWebViewWithoutPages
  ${If} $PassiveMode = 1
    Call NeedsWebView
  ${EndIf}
FunctionEnd

; A silent installation has neither: this section comes before any other of the
; installer's.
Section
  ${If} ${Silent}
    Call NeedsWebView
  ${EndIf}
SectionEnd
