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
; leads to this app already. An update writes none but one that leads nowhere, and one
; that cannot be read for ten seconds stays as it is. A removal takes one away once and
; does not look either: here it is taken until it is gone, where it leads to this app,
; for ten seconds too.
;
; The registry's keys say where CYFR was installed and in which language. The
; folder is what WebView2 had on disk for windows that are gone, which the app
; itself clears as it starts (apps/prism/shell/src/windows.rs). An app that was
; open as it was removed has WebView2 end a moment after it, and hold the
; folder until then.
Var Tries
Var NoShortcuts
Var Shortcut

; What an installer that was stopped had written beside them goes before anything else,
; whatever this one writes. Tauri's step takes a shortcut for one of an older app by the
; name of that one's program, which the registry has, and writes none where its person
; wanted none.
!macro TakesTheShortcuts
  !insertmacro Goes "$SMPROGRAMS\${PRODUCTNAME}.lnk.next"
  !insertmacro Goes "$DESKTOP\${PRODUCTNAME}.lnk.next"
  DeleteRegValue SHCTX "${UNINSTKEY}" "MainBinaryName"
  StrCpy $NoShortcuts $NoShortcutMode
  StrCpy $NoShortcutMode 1
!macroend

!macro Goes path
  ${For} $Tries 1 40
    Delete "${path}"
    ${IfNot} ${FileExists} "${path}"
      ${Break}
    ${EndIf}
    Sleep 250
  ${Next}
!macroend

!macro NewLink
  !insertmacro ComHlpr_CreateInProcInstance ${CLSID_ShellLink} ${IID_IShellLink} r0 ""
  ${IUnknown::QueryInterface} $0 '("${IID_IPersistFile}",.r1)'
!macroend

!macro LinkIsDone
  ${IUnknown::Release} $1 ""
  ${IUnknown::Release} $0 ""
!macroend

; Reads the shortcut at `path` into a new link, $0, whose file is $1, and says what it is:
; "the app's", "another's", one that leads "nowhere", "none", or "unread". Windows loads one
; that opens and then cannot be read as if it were empty, and says that all is well: one in
; a folder of OneDrive's is so while OneDrive does not run. So what is loaded is a copy,
; which is there only once all of it was read, and whoever looks through that is waited for
; too. What leads nowhere has no path and no item either: This PC has one of these alone.
!macro ReadsShortcut path
  !define /redef COPY "$PLUGINSDIR\${__COUNTER__}.lnk"
  !insertmacro NewLink
  ${For} $Tries 1 40
    StrCpy $Shortcut "unread"
    System::Call 'kernel32::CopyFile(t "${path}", t "${COPY}", i 0) i .r2 ?e'
    Pop $3
    ${If} $2 <> 0
      Push "${COPY}"
      ${IPersistFile::Load} $1 '(s, ${STGM_READ}).r2'
      ${If} $2 <> 0x80070020
        StrCpy $Shortcut "nowhere"
        ${Break}
      ${EndIf}
    ${ElseIf} $3 = 2
    ${OrIf} $3 = 3
      StrCpy $Shortcut "none"
      ${Break}
    ${EndIf}
    Sleep 250
  ${Next}
  ${If} $Shortcut == "nowhere"
  ${AndIf} $2 = 0
    ${IShellLink::GetPath} $0 '(.r3, ${MAX_PATH}, 0, ${SLGP_RAWPATH})'
    ${IShellLink::GetIDList} $0 '(.r4)'
    System::Call 'ole32::CoTaskMemFree(p r4)'
    ${If} $3 == "$INSTDIR\${MAINBINARYNAME}.exe"
      StrCpy $Shortcut "the app's"
    ${ElseIf} $3 != ""
    ${OrIf} $4 P<> 0
      StrCpy $Shortcut "another's"
    ${EndIf}
  ${EndIf}
!macroend

!macro ShortcutStands path
  !insertmacro ReadsShortcut "${path}"
  ${If} $Shortcut == "unread"
    !insertmacro LinkIsDone
  ${ElseIf} $UpdateMode = 1
  ${AndIf} $Shortcut != "nowhere"
    !insertmacro LinkIsDone
  ${Else}
    ${If} $Shortcut != "the app's"
      !insertmacro LinkIsDone
      !insertmacro NewLink
    ${EndIf}
    Push "$INSTDIR\${MAINBINARYNAME}.exe"
    ${IShellLink::SetPath} $0 '(s)'
    Push "$INSTDIR"
    ${IShellLink::SetWorkingDirectory} $0 '(s)'
    ${IUnknown::QueryInterface} $0 '("${IID_IPropertyStore}",.r2)'
    System::Call 'Oleaut32::SysAllocString(w "${BUNDLEID}") p.r3'
    System::Call '*${SYSSTRUCT_PROPERTYKEY}(${PKEY_AppUserModel_ID})p.r4'
    System::Call '*${SYSSTRUCT_PROPVARIANT}(${VT_BSTR},,&i${NSIS_PTR_SIZE} $3)p.r5'
    ${IPropertyStore::SetValue} $2 '($4,$5)'
    ${IPropertyStore::Commit} $2 ""
    System::Call 'Oleaut32::SysFreeString(p r3)'
    System::Free $4
    System::Free $5
    ${IUnknown::Release} $2 ""
    Push "${path}.next"
    ${IPersistFile::Save} $1 '(s,1).r2'
    !insertmacro LinkIsDone
    ${If} $2 = 0
      !insertmacro OnTheDisk "${path}.next"
      !insertmacro Moves "${path}.next" "${path}"
    ${EndIf}
    !insertmacro Goes "${path}.next"
  ${EndIf}
!macroend

!macro ShortcutGoes path
  !insertmacro Goes "${path}.next"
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
  ${OrIf} $NoShortcuts <> 1
    !insertmacro ShortcutStands "$SMPROGRAMS\${PRODUCTNAME}.lnk"
    ${If} $UpdateMode = 1
    ${OrIf} $PassiveMode = 1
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
