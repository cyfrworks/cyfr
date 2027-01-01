; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; What Tauri's installer leaves for its app to remove. The registry's keys say
; where CYFR was installed and in which language. The folder is what WebView2
; had on disk for windows that are gone, which the app itself clears as it
; starts (apps/prism/shell/src/windows.rs). An app that was open as it was
; removed has WebView2 end a moment after it, and hold the folder until then.
Var Tries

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

!macro NSIS_HOOK_POSTUNINSTALL
  ${If} $UpdateMode <> 1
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
