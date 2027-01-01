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

; The app starts cyfr-dial, which has its own file open for as long as it runs,
; and a file that is open is neither replaced nor removed. So first the app ends,
; which would start another, and then each that is left, until the file goes.
!macro DialEnds
  !insertmacro CheckIfAppIsRunning "$INSTDIR\${MAINBINARYNAME}.exe" "${PRODUCTNAME}"
  ${For} $Tries 1 40
    Delete "$INSTDIR\cyfr-dial.exe"
    ${IfNot} ${FileExists} "$INSTDIR\cyfr-dial.exe"
      ${Break}
    ${EndIf}
    !insertmacro RestartManager_StartSession $RestartManagerSession
    ${If} $RestartManagerSession != ""
      !insertmacro RestartManager_RegisterFile $RestartManagerSession "$INSTDIR\cyfr-dial.exe"
      ${If} $0 = 0
        System::Call 'RSTRTMGR::RmShutdown(p $RestartManagerSession, i ${RmForceShutdown}, p 0) i .r0'
      ${EndIf}
      !insertmacro RestartManager_EndSession $RestartManagerSession
    ${EndIf}
    Sleep 250
  ${Next}
!macroend

!macro NSIS_HOOK_PREINSTALL
  !insertmacro DialEnds
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  !insertmacro DialEnds
!macroend
