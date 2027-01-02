; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; What the installer and the uninstaller do before they change anything, in the
; place of Tauri's own step of this name: that one ends whoever has the app's
; program open, a backup that reads it too, and asks after no other file. Then the
; installer has the newer CYFR take its place (`place.nsh`). It is where both begin.
;
; A file that is open is neither replaced nor removed. What runs from a file of
; CYFR's is ended: the app, which is asked about first where there is a window to
; ask in, and with it each cyfr-dial. Whoever else has one open is waited for, for
; ten seconds, and ended by nobody: then the person is told who it is. Until every
; file is free nothing is changed, and whoever gives up has the app again that was
; open.
!macroundef CheckIfAppIsRunning
!macro CheckIfAppIsRunning executablePath productName
  !insertmacro Alone
  StrCpy $Ended $UpdateMode
  ${Do}
    ${For} $Tries 1 20
      StrCpy $Held ""
      StrCpy $Holder ""
      !insertmacro Frees "$INSTDIR\${MAINBINARYNAME}.exe"
      !insertmacro Frees "$INSTDIR\cyfr-dial.exe"
      !insertmacro Frees "$INSTDIR\licences.txt"
      !insertmacro Frees "$INSTDIR\uninstall.exe"
      ${If} $Held == ""
        ${Break}
      ${EndIf}
      Sleep 500
    ${Next}
    ${If} $Held == ""
      ${ExitDo}
    ${EndIf}
    ${If} $Holder == ""
      StrCpy $Holder "Another program"
    ${EndIf}
    StrCpy $0 "$Holder has a file of ${productName} open: $Held"
    ${If} ${Cmd} `MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "$0$\r$\n$\r$\nClose that program, then press Retry." /SD IDCANCEL IDCANCEL`
      ${If} ${Silent}
        !insertmacro WriteErrorToConsole "$0$\n"
      ${EndIf}
      !insertmacro GivesUp
    ${EndIf}
  ${Loop}
  !ifndef __UNINSTALL__
    SetOverwrite on
    !insertmacro TakesItsPlace
    !insertmacro TakesTheShortcuts
    SetOverwrite off
  !endif
!macroend

; Notes `path` where it is open, and ends what runs from it. An uninstaller that
; another program waits for runs from its own file, and leaves that.
!macro Frees path
  ${If} $Held == ""
  ${AndIf} "${path}" != $EXEPATH
  ${AndIf} ${FileExists} "${path}"
    ; One that is marked read-only is refused as such, open or not. NSIS takes the
    ; mark off too before it writes or removes a file.
    SetFileAttributes "${path}" NORMAL
    ; To be written and to be removed, whatever others let it be shared for. Only
    ; 32 is that it is open: what else is refused is NSIS's own to say.
    System::Call 'kernel32::CreateFile(t "${path}", i 0x40010000, i 7, p 0, i 3, i 0, p 0) p .r0 ?e'
    Pop $1
    ${If} $0 P<> -1
      System::Call 'kernel32::CloseHandle(p r0)'
    ${ElseIf} $1 = 32
      StrCpy $Held "${path}"
      !insertmacro Asks "${path}"
    ${EndIf}
  ${EndIf}
!macroend

; Asks Windows who has `path` open, ends what runs from it, and notes by what name
; its person knows who has: one that has none goes by its file's.
!macro Asks path
  !insertmacro RestartManager_StartSession $RestartManagerSession
  ${If} $RestartManagerSession != ""
    !insertmacro RestartManager_RegisterFile $RestartManagerSession "${path}"
    ; Up to 32 of Windows' RM_PROCESS_INFO, each of 668 bytes: first which process
    ; it is, and then what it is called.
    System::Alloc 21376
    Pop $1
    StrCpy $2 32
    System::Call 'RSTRTMGR::RmGetList(i $RestartManagerSession, *i .r3, *i r2r2, p r1, *i .r3) i .r0'
    ${If} $0 <> 0
      StrCpy $2 0
    ${EndIf}
    ${While} $2 > 0
      IntOp $2 $2 - 1
      IntOp $3 $2 * 668
      IntPtrOp $3 $1 + $3
      System::Call '*$3(i .r4, i, i, &w256 .r5)'
      StrCpy $6 ""
      System::Call 'kernel32::OpenProcess(i 0x1000, i 0, i r4) p .r4'
      ${If} $4 P<> 0
        StrCpy $7 ${NSIS_MAX_STRLEN}
        System::Call 'kernel32::QueryFullProcessImageName(p r4, i 0, t .r6, *i r7r7) i .r0'
        System::Call 'kernel32::CloseHandle(p r4)'
      ${EndIf}
      System::Call 'shlwapi::StrTrim(t r5r5, t " ")'
      ${If} $5 == ""
      ${AndIf} $6 != ""
        ${GetFileName} $6 $5
      ${EndIf}
      StrCpy $Holder $5
      ${If} $6 == "${path}"
        !insertmacro Ends $3
      ${EndIf}
    ${EndWhile}
    System::Free $1
    !insertmacro RestartManager_EndSession $RestartManagerSession
  ${EndIf}
!macroend

; Ends the one process that `process` points to, as Windows ends a program for an
; installer: it is told, and ended where it does not go by itself.
!macro Ends process
  ${If} $Ended <> 1
  ${AndIf} $Held == "$INSTDIR\${MAINBINARYNAME}.exe"
    ${IfNot} ${Silent}
    ${AndIf} $PassiveMode <> 1
    ${AndIf} ${Cmd} `MessageBox MB_OKCANCEL|MB_ICONQUESTION "${PRODUCTNAME} is open. Close it and go on?" IDCANCEL`
      !insertmacro GivesUp
    ${EndIf}
    StrCpy $Ended 1
  ${EndIf}
  System::Call 'RSTRTMGR::RmStartSession(*i .r4, i 0, w .r0) i .r0'
  ${If} $0 = 0
    System::Call 'RSTRTMGR::RmRegisterResources(i r4, i 0, p 0, i 1, p ${process}, i 0, p 0) i .r0'
    ${If} $0 = 0
      System::Call 'RSTRTMGR::RmShutdown(i r4, i ${RmForceShutdown}, p 0) i .r0'
    ${EndIf}
    !insertmacro RestartManager_EndSession r4
  ${EndIf}
!macroend

; Nothing was changed. The app is opened again where its person had it open: it
; ended itself for an update, or was ended here.
!macro GivesUp
  ${If} $Ended = 1
    nsis_tauri_utils::RunAsUser "$INSTDIR\${MAINBINARYNAME}.exe" ""
  ${EndIf}
  SetErrorLevel 2
  Quit
!macroend
