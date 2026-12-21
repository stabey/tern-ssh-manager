@echo off
setlocal DisableDelayedExpansion
if "%~1"=="ready" goto ready
rem Parameters are supplied as environment entries by the plugin spawn hook.
rem No per-connection executable file is created or overwritten.
if not defined SSH_MANAGER_CONFIG exit /b 1
if not defined SSH_MANAGER_ALIAS exit /b 1
set "TERM=xterm-256color"
set "SSH_ASKPASS_REQUIRE="
if not defined SSH_MANAGER_ASKPASS goto connect
set "tsm_account=%USERNAME%"
if defined USERDOMAIN set "tsm_account=%USERDOMAIN%\%USERNAME%"
if exist "%SSH_MANAGER_ASKPASS_DIR%\.acl-ok" goto acl_ready
icacls "%SSH_MANAGER_ASKPASS_DIR%" /inheritance:r /grant:r "%tsm_account%:(OI)(CI)F" >nul
if errorlevel 1 goto lock_failed
icacls "%SSH_MANAGER_ASKPASS_DIR%\*" /inheritance:r /grant:r "%tsm_account%:F" >nul
if errorlevel 1 goto lock_failed
type nul > "%SSH_MANAGER_ASKPASS_DIR%\.acl-ok" 2>nul
goto check_ssh_ver
:acl_ready
if not exist "%SSH_MANAGER_ASKPASS%" goto acl_pw
icacls "%SSH_MANAGER_ASKPASS%" /inheritance:r /grant:r "%tsm_account%:F" >nul
if errorlevel 1 goto lock_failed
:acl_pw
if not exist "%SSH_MANAGER_ASKPASS_DIR%\pw-%SSH_MANAGER_ALIAS:~1%" goto check_ssh_ver
icacls "%SSH_MANAGER_ASKPASS_DIR%\pw-%SSH_MANAGER_ALIAS:~1%" /inheritance:r /grant:r "%tsm_account%:F" >nul
if errorlevel 1 goto lock_failed
:check_ssh_ver
if exist "%SSH_MANAGER_ASKPASS_DIR%\.openssh84-ok" goto saved_password
set "ssh_version="
for /f "tokens=1" %%v in ('ssh -V 2^>^&1') do if not defined ssh_version set "ssh_version=%%v"
if not defined ssh_version goto no_ssh_version
set "ssh_version=%ssh_version:OpenSSH_for_Windows_=%"
set "ssh_version=%ssh_version:OpenSSH_=%"
for /f "tokens=1,2 delims=.p, " %%a in ("%ssh_version%") do (
  echo(%%a| findstr /r "^[0-9][0-9]*$" >nul && (
    if %%a GEQ 9 goto mark_openssh84
    if %%a EQU 8 (
      echo(%%b| findstr /r "^[0-9][0-9]*$" >nul && if %%b GEQ 4 goto mark_openssh84
    )
  )
)
:no_ssh_version
call :message SSH_MANAGER_MSG_OLD
goto connect
:mark_openssh84
type nul > "%SSH_MANAGER_ASKPASS_DIR%\.openssh84-ok" 2>nul
:saved_password
set "helper_exe="
if exist "%SSH_MANAGER_ASKPASS_DIR%\helper.path" for /f "usebackq delims=" %%h in ("%SSH_MANAGER_ASKPASS_DIR%\helper.path") do set "helper_exe=%%h"
if not defined helper_exe for %%f in ("%SSH_MANAGER_ASKPASS_DIR%\helper-*.exe") do set "helper_exe=%%~ff"
if not defined helper_exe set "helper_exe=%SSH_MANAGER_ASKPASS_DIR%\helper-4.exe"
if not exist "%helper_exe%" goto no_helper
set "SSH_ASKPASS=%helper_exe%"
set "SSH_ASKPASS_REQUIRE=force"
if not defined DISPLAY set "DISPLAY=1"
:connect
if "%SSH_MANAGER_FORWARD%"=="-N" call :message SSH_MANAGER_MSG_CONNECTING
if defined SSH_MANAGER_READY goto tracked
ssh %SSH_MANAGER_FORWARD% -F "%SSH_MANAGER_CONFIG%" "%SSH_MANAGER_ALIAS%"
exit /b %errorlevel%
:tracked
set SSH_MANAGER_CALLBACK="%~f0" ready
ssh -o PermitLocalCommand=yes -o "LocalCommand=cmd.exe /d /c call %%%%SSH_MANAGER_CALLBACK%%%%" %SSH_MANAGER_FORWARD% -F "%SSH_MANAGER_CONFIG%" "%SSH_MANAGER_ALIAS%"
exit /b %errorlevel%
:ready
if not defined SSH_MANAGER_READY exit /b 0
if defined SSH_MANAGER_REMOTE_READY goto ready_remote
rem ctl routes by environment, not a --window argument in the action.
rem Clear the pane override and pin the originating window for the callback.
set "TERN_PANE="
set "TERN_WINDOW_KEY=%SSH_MANAGER_WINDOW%"
if not defined TERN_EXE goto ready_after_ctl
"%TERN_EXE%" ctl plugins run "plugin.ssh-manager.%SSH_MANAGER_READY%" >nul 2>nul
goto ready_after_ctl
:ready_remote
if not defined SSH_MANAGER_ASKPASS_DIR goto ready_after_ctl
if not exist "%SSH_MANAGER_ASKPASS_DIR%" mkdir "%SSH_MANAGER_ASKPASS_DIR%" >nul 2>nul
type nul > "%SSH_MANAGER_ASKPASS_DIR%\ready-%SSH_MANAGER_READY%" 2>nul
:ready_after_ctl
if "%SSH_MANAGER_FORWARD%"=="-N" call :message SSH_MANAGER_MSG_ACTIVE
exit /b 0
:no_helper
call :message SSH_MANAGER_MSG_HELPER
goto connect
:lock_failed
set "acl_error=%errorlevel%"
setlocal EnableDelayedExpansion
echo(!SSH_MANAGER_MSG_ACL! [icacls: !acl_error!] 1>&2
exit /b 1
:message
setlocal EnableDelayedExpansion
echo(!%~1!
exit /b 0
