; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; How the installer puts a newer CYFR in the place of an older one, which Tauri's own
; steps write over file by file: stopped at one, by a power cut too, they leave a part
; of each.
;
; All of the newer CYFR is laid in a folder beside the older, `next`, and is on the disk
; before anything else is done. Windows puts one file in another's place in one step,
; and never several. So the app's own program goes first: until it has, all of the older
; CYFR is as it was, and from then on it is the newer one. What is not in its place yet
; where the installer or the computer is stopped right then, the app puts there as it
; starts next, before it uses any of it (`finishes` in apps/prism/shell/src/update.rs),
; and so does the next installer. What Tauri's own steps write after this is there
; already, and they leave it.
;
; That the change has begun is known by the app's program alone: it has gone from `next`.
; So it is the first that is laid there, and the last that is taken away.
!define BESIDE "$INSTDIR\next"

!macro TakesItsPlace
  ; One that was stopped after its first step is ended before another begins.
  ${IfNot} ${FileExists} "${BESIDE}\${MAINBINARYNAME}.exe"
    !insertmacro Takes "uninstall.exe"
    !insertmacro TakeTheRest
  ${EndIf}
  !insertmacro Clears
  CreateDirectory "${BESIDE}"
  SetOverwrite on
  File "/oname=${BESIDE}\${MAINBINARYNAME}.exe" "${MAINBINARYSRCPATH}"
  File "/oname=${BESIDE}\cyfr-dial.exe" "${DIAL}"
  File "/oname=${BESIDE}\licences.txt" "${LICENCES}"
  WriteUninstaller "${BESIDE}\uninstall.exe"
  StrCpy $Held ""
  !insertmacro OnTheDisk "${BESIDE}\${MAINBINARYNAME}.exe"
  !insertmacro OnTheDisk "${BESIDE}\cyfr-dial.exe"
  !insertmacro OnTheDisk "${BESIDE}\licences.txt"
  !insertmacro OnTheDisk "${BESIDE}\uninstall.exe"
  ; Whatever may not go is known before the first of them goes.
  !insertmacro MayGo "$INSTDIR\cyfr-dial.exe"
  !insertmacro MayGo "$INSTDIR\licences.txt"
  !insertmacro MayGo "$INSTDIR\uninstall.exe"
  ${If} $Held == ""
    !insertmacro Takes "${MAINBINARYNAME}.exe"
  ${EndIf}
  ${If} $Held != ""
    !insertmacro Clears
    StrCpy $0 "${PRODUCTNAME} could not be put in $INSTDIR. Nothing was changed. Is there room on the disk, may you change that folder, and does no other program use it?"
    ${If} ${Silent}
      !insertmacro WriteErrorToConsole "$0$\n"
    ${Else}
      MessageBox MB_OK|MB_ICONEXCLAMATION "$0"
    ${EndIf}
    !insertmacro GivesUp
  ${EndIf}
  !insertmacro TakeTheRest
  SetOverwrite off
!macroend

; Takes `next` away, where nothing has begun.
!macro Clears
  Delete "${BESIDE}\cyfr-dial.exe"
  Delete "${BESIDE}\licences.txt"
  Delete "${BESIDE}\uninstall.exe"
  RMDir /r "${BESIDE}"
!macroend

; What goes with the app's program. Of one that is not in `next`, or that another
; program has just opened, nothing is said: it is tried again.
!macro TakeTheRest
  !insertmacro Takes "cyfr-dial.exe"
  !insertmacro Takes "licences.txt"
  StrCpy $Held ""
!macroend

; Puts a file of `next` in its place, in one step that is on the disk as it returns,
; and notes it where that could not be. A virus scanner opens what has just been
; written or has just run, and until it is done Windows refuses with 5 or 32: it is
; tried again for ten seconds.
!macro Takes name
  ${For} $Tries 1 40
    System::Call 'kernel32::MoveFileEx(t "${BESIDE}\${name}", t "$INSTDIR\${name}", i 9) i .r0 ?e'
    Pop $1
    ${If} $0 <> 0
      ${Break}
    ${EndIf}
    ${If} $1 <> 5
    ${AndIf} $1 <> 32
      ${Break}
    ${EndIf}
    Sleep 250
  ${Next}
  ${If} $0 = 0
    StrCpy $Held "${name}"
  ${EndIf}
!macroend

; Notes a file that is there and that its person may not have replaced.
!macro MayGo path
  ${If} ${FileExists} "${path}"
    System::Call 'kernel32::CreateFile(t "${path}", i 0x10000, i 7, p 0, i 3, i 0, p 0) p .r0'
    ${If} $0 P<> -1
      System::Call 'kernel32::CloseHandle(p r0)'
    ${Else}
      StrCpy $Held "${path}"
    ${EndIf}
  ${EndIf}
!macroend

; Returns once all of a file is on the disk, and notes it where that could not be.
!macro OnTheDisk path
  System::Call 'kernel32::CreateFile(t "${path}", i 0x40000000, i 7, p 0, i 3, i 0, p 0) p .r0'
  System::Call 'kernel32::FlushFileBuffers(p r0) i .r1'
  System::Call 'kernel32::CloseHandle(p r0)'
  ${If} $1 = 0
    StrCpy $Held "${path}"
  ${EndIf}
!macroend
