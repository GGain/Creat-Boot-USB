@echo off
rem SPDX-License-Identifier: MIT
rem See LICENSE in this folder for the full license text.
setlocal
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0ISO-Boot-USB.ps1"
if errorlevel 1 pause
