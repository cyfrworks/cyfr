; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; An installer that is opened by hand over an older CYFR keeps it until the newer one
; takes its place (`place.nsh`). Tauri's page for that, *Already Installed*, advises to
; remove the older one first and has that chosen: whoever stops after it has none.
;
; What that page does last is to lead the keyboard to its first choice, which Windows
; then chooses. Here it is led to the other, *Do not uninstall*, which is chosen, and
; the page says what happens. Its person may still choose the first.
!macro ChoosesToKeep option
  !if "${option}" == "$ReinstallFirstOption"
    ${If} $VersionCompareResult = 1
      SendMessage $ReinstallLabel ${WM_SETTEXT} 0 "STR:${PRODUCTNAME} $ExistingVersion is installed. ${PRODUCTNAME} ${VERSION} replaces it, and your data stays. You don't need to uninstall it first."
    ${EndIf}
    ${If} $VersionCompareResult = 1
    ${AndIf} $ReinstallPageCheck <> 1
      StrCpy $ReinstallPageCheck 2
      ${NSD_Uncheck} $ReinstallFirstOption
      ${NSD_Check} $ReinstallSecondOption
      !insertmacro __NSD_SetFocus $ReinstallSecondOption
    ${Else}
      !insertmacro __NSD_SetFocus $ReinstallFirstOption
    ${EndIf}
  !else
    !insertmacro __NSD_SetFocus ${option}
  !endif
!macroend
!define /redef NSD_SetFocus "!insertmacro ChoosesToKeep "

; Without pages nobody chose, and the page takes that for the second choice: over the
; same version it is to remove CYFR. It is installed over, as by the first.
!macro ReadsWhatIsChosen option into
  !insertmacro __NSD_GetState ${option} ${into}
  !if "${option}" == "$ReinstallFirstOption"
    ${If} $PassiveMode = 1
    ${AndIf} $VersionCompareResult = 0
      StrCpy ${into} ${BST_CHECKED}
    ${EndIf}
  !endif
!macroend
!define /redef NSD_GetState "!insertmacro ReadsWhatIsChosen "
