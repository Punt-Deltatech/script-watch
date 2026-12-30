@echo off
setlocal
title Script Watch for Roblox Studio
set "SW_VERSION=1.1.1"
set "SW_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "SW_APP=%~dp0app\ScriptWatch.ps1"

if not exist "%SW_APP%" goto notextracted
if not exist "%SW_PS%" goto nopowershell

rem Ask PowerShell whether this PC allows the program. This changes no setting.
"%SW_PS%" -NoProfile -Command "if($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage'){exit 3}; foreach($s in 'MachinePolicy','UserPolicy'){$p=Get-ExecutionPolicy -Scope $s; if($p -eq 'Restricted' -or $p -eq 'AllSigned'){exit 4}}; exit 0"
if errorlevel 1 goto blocked

rem "Bypass" is for this one run only. It does not change the settings of the PC.
"%SW_PS%" -NoProfile -ExecutionPolicy Bypass -File "%SW_APP%" start -LauncherVersion %SW_VERSION%
if errorlevel 3 goto blocked
if errorlevel 2 goto end
if errorlevel 1 goto blocked
goto end

:notextracted
echo.
echo Extract the zip first.
echo Right-click the zip file, choose "Extract All", then open the new folder
echo and double-click "Start Script Watch" there.
goto end

:nopowershell
echo.
echo Windows PowerShell was not found on this PC, so Script Watch cannot run.
goto end

:blocked
echo.
echo Windows did not let Script Watch run.
echo On a work or school computer, the organisation may block scripts.
echo Ask the person who manages this computer. Script Watch changes no settings.
goto end

:end
echo.
echo Press any key to close this window.
pause >nul
