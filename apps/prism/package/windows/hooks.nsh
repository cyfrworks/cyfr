; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; What Tauri's installer leaves undone.
;
; It writes a shortcut, opens it again to give it the app's id, and saves it
; without looking whether it was opened. Where anything else reads it at that
; moment, what is saved leads nowhere, and no removal takes it for the app's.
; So each is written here once more, in one piece, until it is saved: with what
; its person gave it, a key or a size, where it leads to this app already. A
; removal takes one away once and does not look either: here it is taken until
; it is gone, where it leads to this app. Each is tried for ten seconds.
;
; The registry's keys say where CYFR was installed and in which language. The
; folder is what WebView2 had on disk for windows that are gone, which the app
; itself clears as it starts (apps/prism/shell/src/windows.rs). An app that was
; open as it was removed has WebView2 end a moment after it, and hold the
; folder until then.
Var Tries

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
  ${For} $Tries 1 40
    Push "${path}"
    ${IPersistFile::Save} $1 '(s,1).r2'
    ${If} $2 = 0
      ${Break}
    ${EndIf}
    Sleep 250
  ${Next}
  ${IUnknown::Release} $1 ""
  ${IUnknown::Release} $0 ""
!macroend

!macro ShortcutGoes path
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

; Where the installer asks, its last page offers the one on the desktop.
!macro NSIS_HOOK_PREFINISHPAGE
  Function DesktopShortcutStands
    !insertmacro ShortcutStands "$DESKTOP\${PRODUCTNAME}.lnk"
  FunctionEnd
  !define /redef MUI_FINISHPAGE_SHOWREADME_FUNCTION DesktopShortcutStands
!macroend

!macro NSIS_HOOK_POSTINSTALL
  ${If} $UpdateMode <> 1
  ${AndIf} $NoShortcutMode <> 1
    !insertmacro ShortcutStands "$SMPROGRAMS\${PRODUCTNAME}.lnk"
    ${If} $PassiveMode = 1
    ${OrIf} ${Silent}
      Call DesktopShortcutStands
    ${EndIf}
  ${EndIf}
!macroend

!macro NSIS_HOOK_POSTUNINSTALL
  ${If} $UpdateMode <> 1
    !insertmacro ShortcutGoes "$SMPROGRAMS\${PRODUCTNAME}.lnk"
    !insertmacro ShortcutGoes "$DESKTOP\${PRODUCTNAME}.lnk"
    DeleteRegKey HKCU "${MANUPRODUCTKEY}"
    DeleteRegKey /ifempty HKCU "${MANUKEY}"
    ${For} $Tries 1 40
      ${If} $DeleteAppDataCheckboxState = 1
        RMDir /r "$LOCALAPPDATA\${BUNDLEID}"
      ${Else}
        RMDir /r "$LOCALAPPDATA\${BUNDLEID}\contexts"
      ${EndIf}
      ${IfNot} ${FileExists} "$LOCALAPPDATA\${BUNDLEID}\contexts\*.*"
        ${Break}
      ${EndIf}
      Sleep 250
    ${Next}
  ${EndIf}
!macroend

; Ends each program that runs from the file `path`, and nothing else that has it
; open. Windows lets a person end their own alone.
!macro RunsNoMore path
  System::Alloc 16384
  Pop $1
  System::Call 'psapi::EnumProcesses(p r1, i 16384, *i .r2) i .r0'
  ${If} $0 = 0
    StrCpy $2 0
  ${EndIf}
  IntOp $2 $2 / 4
  ${While} $2 > 0
    IntOp $2 $2 - 1
    IntOp $3 $2 * 4
    IntPtrOp $3 $1 + $3
    System::Call '*$3(i .r4)'
    ; To be asked what it runs from, and to be ended.
    System::Call 'kernel32::OpenProcess(i 0x1001, i 0, i r4) p .r5'
    ${If} $5 P<> 0
      StrCpy $6 ""
      StrCpy $7 ${NSIS_MAX_STRLEN}
      System::Call 'kernel32::QueryFullProcessImageName(p r5, i 0, t .r6, *i r7r7) i .r0'
      ${If} $6 == "${path}"
        System::Call 'kernel32::TerminateProcess(p r5, i 0)'
      ${EndIf}
      System::Call 'kernel32::CloseHandle(p r5)'
    ${EndIf}
  ${EndWhile}
  System::Free $1
!macroend

; A file that is open is neither replaced nor removed, and cyfr-dial has its own
; open for as long as it runs. It ends with the app, which ends here first: one
; that is there two seconds later has lost its app, and is ended. Whoever else has
; the file open is waited for, ten seconds in all, and ended by nobody: then the
; person is told, and nothing is changed before they have let it go.
!macro DialGoes
  !insertmacro CheckIfAppIsRunning "$INSTDIR\${MAINBINARYNAME}.exe" "${PRODUCTNAME}"
  ${Do}
    ${For} $Tries 1 40
      Delete "$INSTDIR\cyfr-dial.exe"
      ${IfNot} ${FileExists} "$INSTDIR\cyfr-dial.exe"
        ${Break}
      ${EndIf}
      ${If} $Tries = 9
        !insertmacro RunsNoMore "$INSTDIR\cyfr-dial.exe"
      ${EndIf}
      Sleep 250
    ${Next}
    ${IfNot} ${FileExists} "$INSTDIR\cyfr-dial.exe"
      ${ExitDo}
    ${EndIf}
    StrCpy $0 "Another program has a file of ${PRODUCTNAME} open: $INSTDIR\cyfr-dial.exe"
    ${If} ${Cmd} `MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$0$\r$\n$\r$\nClose that program, then press Retry." /SD IDCANCEL IDCANCEL`
      ${If} ${Silent}
        !insertmacro WriteErrorToConsole "$0$\n"
      ${EndIf}
      Abort "$0"
    ${EndIf}
  ${Loop}
!macroend

!macro NSIS_HOOK_PREINSTALL
  !insertmacro DialGoes
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  !insertmacro DialGoes
!macroend
