; VeriCarry per-user Windows installer.
;
; Installs under %LOCALAPPDATA%\Programs\VeriCarry because everything the
; product keeps is per-user: config in %USERPROFILE%\.vericarry, DPAPI-bound
; credentials, and the HKCU Run autostart entry the tray writes. No elevation
; prompt, no machine-wide state.
;
; Defines supplied by the caller:
;   VERSION     e.g. 2.2.8-41 (required)
;   STAGE       directory holding vericarry-tray.exe, vericarry-server.exe,
;               runtime DLLs and *.resources bundles (required)
;   OUT         output setup executable (required)
;   ICON        .ico for the installer and shortcuts (optional)
;   VERSIONQUAD  x.x.x.x for the file version resource (optional)

Unicode true

!ifndef VERSION
  !error "VERSION define is required"
!endif
!ifndef STAGE
  !error "STAGE define is required"
!endif
!ifndef OUT
  !error "OUT define is required"
!endif

!include "LogicLib.nsh"
!include "MUI2.nsh"

!ifdef ICON
  Icon "${ICON}"
  UninstallIcon "${ICON}"
!endif

Name "VeriCarry ${VERSION}"
OutFile "${OUT}"
InstallDir "$LOCALAPPDATA\Programs\VeriCarry"
InstallDirRegKey HKCU "Software\VeriCarry" "InstallDir"
RequestExecutionLevel user
ShowInstDetails show
ShowUninstDetails show

!ifdef VERSIONQUAD
  VIProductVersion "${VERSIONQUAD}"
  VIAddVersionKey "ProductName" "VeriCarry"
  VIAddVersionKey "ProductVersion" "${VERSION}"
  VIAddVersionKey "FileVersion" "${VERSION}"
  VIAddVersionKey "CompanyName" "Mr.Simi (slamfinger)"
  VIAddVersionKey "FileDescription" "VeriCarry installer"
  VIAddVersionKey "LegalCopyright" "Copyright 2026 Mr.Simi (slamfinger)"
!endif

!define MUI_ABORTWARNING
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\vericarry-tray.exe"
!define MUI_FINISHPAGE_RUN_TEXT "Start VeriCarry now"
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "English"
!insertmacro MUI_LANGUAGE "SimpChinese"

Section "VeriCarry" SecMain
  SectionIn RO
  SetOutPath "$INSTDIR"
  File /r "${STAGE}\*.*"
  WriteUninstaller "$INSTDIR\Uninstall VeriCarry.exe"

  CreateDirectory "$SMPROGRAMS\VeriCarry"
  CreateShortcut "$SMPROGRAMS\VeriCarry\VeriCarry.lnk" \
    "$INSTDIR\vericarry-tray.exe" "" "$INSTDIR\vericarry-tray.exe" 0
  CreateShortcut "$SMPROGRAMS\VeriCarry\Uninstall VeriCarry.lnk" \
    "$INSTDIR\Uninstall VeriCarry.exe" "" "$INSTDIR\Uninstall VeriCarry.exe" 0

  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry" \
    "DisplayName" "VeriCarry"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry" \
    "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry" \
    "Publisher" "Mr.Simi (slamfinger)"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry" \
    "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry" \
    "DisplayIcon" "$INSTDIR\vericarry-tray.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry" \
    "UninstallString" '"$INSTDIR\Uninstall VeriCarry.exe"'
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry" \
    "QuietUninstallString" '"$INSTDIR\Uninstall VeriCarry.exe" /S'
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry" \
    "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry" \
    "NoRepair" 1
  WriteRegStr HKCU "Software\VeriCarry" "InstallDir" "$INSTDIR"
SectionEnd

Section "Uninstall"
  ; The tray's own HKCU Run entry is removed only when it names the
  ; executable being uninstalled, so a relocated install's entry is not lost.
  ReadRegStr $0 HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "VeriCarry"
  ${If} $0 == '"$INSTDIR\vericarry-tray.exe"'
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "VeriCarry"
  ${EndIf}
  Delete "$SMPROGRAMS\VeriCarry\VeriCarry.lnk"
  Delete "$SMPROGRAMS\VeriCarry\Uninstall VeriCarry.lnk"
  RMDir "$SMPROGRAMS\VeriCarry"
  ${If} $INSTDIR != ""
    RMDir /r "$INSTDIR"
  ${EndIf}
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\VeriCarry"
  DeleteRegKey HKCU "Software\VeriCarry"
SectionEnd
