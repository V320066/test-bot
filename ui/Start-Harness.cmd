@echo off
REM Launch the harness UI.
REM
REM -STA is REQUIRED: WinForms will not run on an MTA thread, and
REM powershell.exe defaults to MTA. Without it the form never appears.
REM
REM If -ExecutionPolicy Bypass is blocked by group policy on this machine,
REM STOP and say so rather than working around it - see RUNBOOK-AVD.md.
powershell.exe -STA -ExecutionPolicy Bypass -NoProfile -File "%~dp0Start-Harness.ps1" %*
