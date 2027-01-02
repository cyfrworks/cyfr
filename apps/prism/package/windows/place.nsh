; SPDX-License-Identifier: Apache-2.0
; Copyright 2026 CYFR Works Inc.
;
; How the installer puts a newer CYFR in the place of an older one, which Tauri's own
; steps write over file by file: stopped at one, by a power cut too, they leave a part
; of each.
;
; All of the newer CYFR is laid in a folder beside the older and is on the disk before
; anything else is done. Windows puts one file in another's place in one step, and never
; several. So the app's own program goes first: until it has, all of the older CYFR is as
; it was, and from then on it is the newer one. What is not in its place yet where the
; installer or the computer is stopped right then, the app puts there as it starts next,
; before it uses any of it (apps/prism/platform/src/laid.rs). What Tauri's own steps
; write after this is there already, and they leave it.
;
; The last that is laid is the file `release`, which says which release lies there, whole.
; Only the installer that laid it, once its program is in its place, and an app of that
; very release take anything from there: an older CYFR never gets a file of a newer one,
; whatever is left of an installer that gave up or was stopped. No folder is laid twice,
; as what lies there may still be what its app needs: another installer takes the next
; number, and all of them go once one is done. Each goes by the names of what was laid,
; `release` first, since somebody else's file may lie beside.
!define LAID "$INSTDIR\cyfr-next"
!define MOST_LAID 9
Var Beside
Var Nth

; One installer, uninstaller or app that is starting changes what lies here at a time.
; Windows has it free again once this one is done or has ended, however it did.
;
; An installer waits for the one at work, for half a minute: whoever removes CYFR and
; installs it again has the uninstaller go on as a copy of itself, which waits up to ten
; seconds for what WebView2 still holds, when Windows' list has let go of it already. An
; uninstaller does not wait, since a silent one that came second would take away what was
; installed after it was asked. Whoever gives up has changed nothing, and opens nothing
; either, in the way of the one at work.
!macro Alone
  System::Call 'kernel32::CreateMutex(p 0, i 0, t "Local\cyfr-installs") p .r2'
  System::Call 'kernel32::WaitForSingleObject(p r2, i 0) i .r0'
  !ifndef __UNINSTALL__
    ; 258 is that somebody has it.
    ${If} $0 = 258
      DetailPrint "Waiting for another installation or removal of ${PRODUCTNAME}..."
      System::Call 'kernel32::WaitForSingleObject(p r2, i 30000) i .r0'
    ${EndIf}
  !endif
  ; 128 is that whoever had it ended without a word.
  ${If} $0 <> 0
  ${AndIf} $0 <> 128
    !insertmacro Leaves "${PRODUCTNAME} is already being installed or removed. Nothing was changed. Wait until that is done, then try again."
  ${EndIf}
  !ifndef __UNINSTALL__
    ; What its page or its start saw may be another by now: a newer one that came first
    ; stays.
    ReadRegStr $1 SHCTX "${UNINSTKEY}" "DisplayVersion"
    nsis_tauri_utils::SemverCompare "${VERSION}" $1
    Pop $0
    ${If} $0 = -1
      !insertmacro Leaves "A newer version of ${PRODUCTNAME} ($1) is already installed. Nothing was changed."
    ${EndIf}
  !endif
!macroend

; Says why, and ends with nothing changed.
!macro Leaves why
  !insertmacro Says "${why}"
  ; Tauri's own first step has made the folder, if it was not there.
  !ifndef __UNINSTALL__
    SetOutPath "$TEMP"
    RMDir "$INSTDIR"
  !endif
  SetErrorLevel 2
  Quit
!macroend

!macro TakesItsPlace
  !insertmacro EachLaid ClearsHalf
  !insertmacro HasRoom
  StrCpy $Held ""
  !insertmacro Lays
  ; Whatever may not go is known before the first of them goes.
  !insertmacro MayGo "$INSTDIR\cyfr-dial.exe"
  !insertmacro MayGo "$INSTDIR\licences.txt"
  !insertmacro MayGo "$INSTDIR\uninstall.exe"
  ${If} $Held == ""
    !insertmacro Takes "${MAINBINARYNAME}.exe"
    ${If} $0 = 0
      StrCpy $Held "$INSTDIR\${MAINBINARYNAME}.exe"
    ${EndIf}
  ${EndIf}
  ${If} $Held != ""
    !insertmacro Clears $Beside
    !insertmacro Says "${PRODUCTNAME} couldn't be installed in $INSTDIR. Nothing was changed. Close any program that uses that folder, make sure that you can change it, then try again."
    !insertmacro GivesUp
  ${EndIf}
  !insertmacro Takes "cyfr-dial.exe"
  !insertmacro Takes "licences.txt"
!macroend

; Once Tauri's own steps are done. The one that writes the uninstaller where it stands may
; have been stopped at that: this one is whole. Where something could not be put in its
; place, all stays there for the app.
!macro IsInItsPlace
  StrCpy $Held ""
  !insertmacro Takes "uninstall.exe"
  !insertmacro Takes "cyfr-dial.exe"
  !insertmacro Takes "licences.txt"
  ${If} $Held == ""
    !insertmacro EachLaid Clears
  ${EndIf}
!macroend

; Twice what is installed lies there for a moment. What the uninstaller takes is in the
; rest.
!macro HasRoom
  !define /redef /math NEEDS ${ESTIMATEDSIZE} + 2048
  !define /redef /math NEEDS_MB ${NEEDS} / 1024
  System::Call 'kernel32::GetDiskFreeSpaceEx(t "$INSTDIR", *l .r0, p 0, p 0) i .r1'
  System::Int64Op $0 / 1024
  Pop $0
  ${If} $1 <> 0
  ${AndIf} $0 L< ${NEEDS}
    !insertmacro Says "There isn't enough space on this disk: ${PRODUCTNAME} needs ${NEEDS_MB} MB. Nothing was changed."
    !insertmacro GivesUp
  ${EndIf}
!macroend

; Lays all of this CYFR in a folder of its own, and notes what could not be.
!macro Lays
  StrCpy $Beside "${LAID}"
  ${For} $Nth 1 ${MOST_LAID}
    ${IfNot} ${FileExists} "${LAID}-$Nth\*.*"
      StrCpy $Beside "${LAID}-$Nth"
      ${Break}
    ${EndIf}
  ${Next}
  ${If} $Beside == "${LAID}"
    StrCpy $Held "${LAID}"
  ${Else}
    CreateDirectory $Beside
    File "/oname=$Beside\${MAINBINARYNAME}.exe" "${MAINBINARYSRCPATH}"
    File "/oname=$Beside\cyfr-dial.exe" "${DIAL}"
    File "/oname=$Beside\licences.txt" "${LICENCES}"
    WriteUninstaller "$Beside\uninstall.exe"
    !insertmacro OnTheDisk "$Beside\${MAINBINARYNAME}.exe"
    !insertmacro OnTheDisk "$Beside\cyfr-dial.exe"
    !insertmacro OnTheDisk "$Beside\licences.txt"
    !insertmacro OnTheDisk "$Beside\uninstall.exe"
    ${If} $Held == ""
      FileOpen $0 "$Beside\release" w
      FileWrite $0 "${VERSION}$\n"
      FileClose $0
      !insertmacro OnTheDisk "$Beside\release"
    ${EndIf}
  ${EndIf}
!macroend

!macro EachLaid does
  ${For} $Nth 1 ${MOST_LAID}
    !insertmacro ${does} "${LAID}-$Nth"
  ${Next}
!macroend

!macro ClearsHalf laid
  ${IfNot} ${FileExists} "${laid}\release"
    !insertmacro Clears "${laid}"
  ${EndIf}
!macroend

!macro Clears laid
  Delete "${laid}\release"
  Delete "${laid}\cyfr-dial.exe"
  Delete "${laid}\licences.txt"
  Delete "${laid}\uninstall.exe"
  Delete "${laid}\${MAINBINARYNAME}.exe"
  RMDir "${laid}"
!macroend

; Puts a file that was laid in its place, and notes it where it is there still.
!macro Takes name
  !insertmacro Moves "$Beside\${name}" "$INSTDIR\${name}"
  ${If} ${FileExists} "$Beside\${name}"
    StrCpy $Held "$INSTDIR\${name}"
  ${EndIf}
!macroend

; Puts one file in the place of another, in one step that is on the disk as it returns. A
; virus scanner reads what has just been written or has just run, and until it is done
; Windows refuses with 5 or 32: this, and `Opens`, try again for ten seconds.
!macro Moves from to
  ${For} $Tries 1 40
    System::Call 'kernel32::MoveFileEx(t "${from}", t "${to}", i 9) i .r0 ?e'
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
!macroend

; Notes a file that is there and that its person may not have replaced.
!macro MayGo path
  ${If} ${FileExists} "${path}"
    !insertmacro Opens "${path}" 0x10000
    ${If} $0 P<> -1
      System::Call 'kernel32::CloseHandle(p r0)'
    ${Else}
      StrCpy $Held "${path}"
    ${EndIf}
  ${EndIf}
!macroend

; Returns once all of a file is on the disk, and notes it where that could not be, or
; where somebody has it open so that it could not take its place.
!macro OnTheDisk path
  !insertmacro Opens "${path}" 0x40010000
  System::Call 'kernel32::FlushFileBuffers(p r0) i .r1'
  System::Call 'kernel32::CloseHandle(p r0)'
  ${If} $1 = 0
    StrCpy $Held "${path}"
  ${EndIf}
!macroend

; Opens a file to do with it what `access` says, and hands it back in $0, or -1.
!macro Opens path access
  ${For} $Tries 1 40
    System::Call 'kernel32::CreateFile(t "${path}", i ${access}, i 7, p 0, i 3, i 0, p 0) p .r0 ?e'
    Pop $1
    ${If} $0 P<> -1
    ${OrIf} $1 <> 32
      ${Break}
    ${EndIf}
    Sleep 250
  ${Next}
!macroend

; Says it in a box, or in the terminal where there is nobody to press one.
!macro Says what
  StrCpy $0 "${what}"
  ${If} ${Silent}
    !insertmacro WriteErrorToConsole "$0$\n"
  ${Else}
    MessageBox MB_OK|MB_ICONEXCLAMATION "$0"
  ${EndIf}
!macroend
