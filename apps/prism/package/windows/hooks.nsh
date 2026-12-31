; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; What Tauri's installer leaves for its app to remove. The registry's keys say
; where CYFR was installed and in which language. The folder is what WebView2
; had on disk for windows that are gone, which the app itself clears as it
; starts (apps/prism/shell/src/windows.rs). An app that was open as it was
; removed has WebView2 end a moment after it, and hold the folder until then.
Var Tries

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
