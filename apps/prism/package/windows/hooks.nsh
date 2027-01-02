; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; What Tauri's installer leaves undone.
;
; It writes a shortcut in place, opens it again to give it the app's id, and saves it
; without looking whether it was opened, and does part of that in every update too. Cut
; off there, or where anything else reads it at that moment, what is saved leads nowhere,
; and no removal takes it for the app's. So its own step has nothing to do with them
; (`TakesTheShortcuts`), and each is written here alone: beside, in one piece, and then
; in its place in one step, with what its person gave it, a key or a size, where it
; leads to this app already. An update writes none but one that leads nowhere. A
; removal takes one away once and does not look either: here it is taken until
; it is gone, where it leads to this app. Each is tried for ten seconds.
;
; The registry's keys say where CYFR was installed and in which language. The
; folder is what WebView2 had on disk for windows that are gone, which the app
; itself clears as it starts (apps/prism/shell/src/windows.rs). An app that was
; open as it was removed has WebView2 end a moment after it, and hold the
; folder until then.
Var Tries
Var NoShortcuts

; Tauri's step takes a shortcut for one of an older app by the name of that one's program,
; which the registry has, and writes none where its person wanted none.
!macro TakesTheShortcuts
  DeleteRegValue SHCTX "${UNINSTKEY}" "MainBinaryName"
  StrCpy $NoShortcuts $NoShortcutMode
  StrCpy $NoShortcutMode 1
!macroend

!macro ShortcutStands path
  !insertmacro IsShortcutTarget "${path}" "$INSTDIR\${MAINBINARYNAME}.exe"
  Pop $ShortcutTargetMatches
  !insertmacro ComHlpr_CreateInProcInstance ${CLSID_ShellLink} ${IID_IShellLink} r0 ""
  ${If} $ShortcutTargetMatches = 1
    ${IUnknown::QueryInterface} $0 '("${IID_IPersistFile}",.r1)'
    Push "${path}"
    ${IPersistFile::Load} $1 '(s, ${STGM_READWRITE})'
    ${IUnknown::Release} $1 ""
  ${EndIf}
  Push "$INSTDIR\${MAINBINARYNAME}.exe"
  ${IShellLink::SetPath} $0 '(s)'
  Push "$INSTDIR"
  ${IShellLink::SetWorkingDirectory} $0 '(s)'
  ${IUnknown::QueryInterface} $0 '("${IID_IPropertyStore}",.r1)'
  System::Call 'Oleaut32::SysAllocString(w "${BUNDLEID}") p.r2'
  System::Call '*${SYSSTRUCT_PROPERTYKEY}(${PKEY_AppUserModel_ID})p.r3'
  System::Call '*${SYSSTRUCT_PROPVARIANT}(${VT_BSTR},,&i${NSIS_PTR_SIZE} $2)p.r4'
  ${IPropertyStore::SetValue} $1 '($3,$4)'
  ${IPropertyStore::Commit} $1 ""
  System::Call 'Oleaut32::SysFreeString(p r2)'
  System::Free $3
  System::Free $4
  ${IUnknown::Release} $1 ""
  ${IUnknown::QueryInterface} $0 '("${IID_IPersistFile}",.r1)'
  Push "${path}.next"
  ${IPersistFile::Save} $1 '(s,1).r2'
  ${IUnknown::Release} $1 ""
  ${IUnknown::Release} $0 ""
  ${If} $2 = 0
    !insertmacro OnTheDisk "${path}.next"
    !insertmacro Moves "${path}.next" "${path}"
  ${EndIf}
  Delete "${path}.next"
!macroend

; In an update: one that is there, can be opened, and leads nowhere.
!macro ShortcutIsMended path
  Delete "${path}.next"
  ${If} ${FileExists} "${path}"
    !insertmacro Opens "${path}" 0x80000000
    ${If} $0 P<> -1
      System::Call 'kernel32::CloseHandle(p r0)'
      !insertmacro IsShortcutTarget "${path}" ""
      Pop $ShortcutTargetMatches
      ${If} $ShortcutTargetMatches = 1
        !insertmacro ShortcutStands "${path}"
      ${EndIf}
    ${EndIf}
  ${EndIf}
!macroend

!macro ShortcutGoes path
  Delete "${path}.next"
  ${For} $Tries 1 40
    ${IfNot} ${FileExists} "${path}"
      ${Break}
    ${EndIf}
    !insertmacro IsShortcutTarget "${path}" "$INSTDIR\${MAINBINARYNAME}.exe"
    Pop $ShortcutTargetMatches
    ${If} $ShortcutTargetMatches = 1
      !insertmacro UnpinShortcut "${path}"
      Delete "${path}"
    ${ElseIf} $2 != ""
      ; That is where it leads: it is somebody else's. One that cannot be read
      ; leads nowhere, and may be this app's.
      ${Break}
    ${EndIf}
    Sleep 250
  ${Next}
!macroend

; What the app needs is asked as its person leaves the installer's first page,
; or as the installer starts without pages: before the page that may remove an
; older CYFR (`webview.nsh`).
!define MUI_PAGE_CUSTOMFUNCTION_LEAVE NeedsWebView
!define MUI_CUSTOMFUNCTION_GUIINIT NeedsWebViewWithoutPages
!define WEBVIEW "${__FILEDIR__}\webview.nsh"

; Where the installer asks, its last page offers the one on the desktop.
!macro NSIS_HOOK_PREFINISHPAGE
  !include "${WEBVIEW}"
  Function DesktopShortcutStands
    !insertmacro ShortcutStands "$DESKTOP\${PRODUCTNAME}.lnk"
  FunctionEnd
  !define /redef MUI_FINISHPAGE_SHOWREADME_FUNCTION DesktopShortcutStands
!macroend

!macro NSIS_HOOK_POSTINSTALL
  SetOverwrite on
  !insertmacro IsInItsPlace
  ${If} $UpdateMode = 1
    !insertmacro ShortcutIsMended "$SMPROGRAMS\${PRODUCTNAME}.lnk"
    !insertmacro ShortcutIsMended "$DESKTOP\${PRODUCTNAME}.lnk"
  ${ElseIf} $NoShortcuts <> 1
    !insertmacro ShortcutStands "$SMPROGRAMS\${PRODUCTNAME}.lnk"
    ${If} $PassiveMode = 1
    ${OrIf} ${Silent}
      Call DesktopShortcutStands
    ${EndIf}
  ${EndIf}
!macroend

!macro NSIS_HOOK_POSTUNINSTALL
  ; What an installer that was stopped had laid there.
  !insertmacro EachLaid Clears
  RMDir "$INSTDIR"
  ${If} $UpdateMode <> 1
    !insertmacro ShortcutGoes "$SMPROGRAMS\${PRODUCTNAME}.lnk"
    !insertmacro ShortcutGoes "$DESKTOP\${PRODUCTNAME}.lnk"
    DeleteRegKey HKCU "${MANUPRODUCTKEY}"
    DeleteRegKey /ifempty HKCU "${MANUKEY}"
    ; All of it, where its person ticked that, and else what WebView2 had on disk.
    StrCpy $Held "$LOCALAPPDATA\${BUNDLEID}"
    ${If} $DeleteAppDataCheckboxState <> 1
      StrCpy $Held "$Held\contexts"
    ${EndIf}
    ${For} $Tries 1 40
      RMDir /r "$Held"
      ${IfNot} ${FileExists} "$Held\*.*"
        ${Break}
      ${EndIf}
      Sleep 250
    ${Next}
    ${If} $DeleteAppDataCheckboxState = 1
    ${AndIf} ${FileExists} "$Held\*.*"
      !insertmacro Says "Some of ${PRODUCTNAME}'s data is still on this computer, as another program has it open. Close that program, or restart the computer, and then delete this folder:$\r$\n$\r$\n$Held"
    ${EndIf}
  ${EndIf}
!macroend

; Each file of CYFR's is free before anything is changed (`open.nsh`). Tauri looks
; to the app's program alone, by a step that it has defined once this is read, and
; takes right after this.
Var Held
Var Holder
Var Ended
!define OPEN "${__FILEDIR__}\open.nsh"
!include "${__FILEDIR__}\place.nsh"
!include "${__FILEDIR__}\keeps.nsh"
; What the installer lays beside the app, by its path on the machine that packs it
; (`../tauri.sh`).
!define DIAL "$%PACKS_DIAL%"
!define LICENCES "$%PACKS_LICENCES%"

; A file that Windows refuses for another reason, such as its rights, is passed
; over by nobody: a silent installation would put in the rest and say that all is
; well.
AllowSkipFiles off

!macro NSIS_HOOK_PREINSTALL
  !include "${OPEN}"
!macroend
