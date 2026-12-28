' Summary: Launch the WUD recovery worker without a visible console.
' Description: Launch the WUD recovery worker without a visible console.
' Name: LaunchWUDRecovery.vbs
' Component: WUD registry recovery
' Maintainer: HomeLab
' Execution: Scheduled launcher
' Trigger: \HomeLab\Docker\WUD\RecoverRegistry at 04:20, 04:50, 16:20 and 16:50 local time
' Parameters: None
' Dependencies: Windows Script Host, PowerShell 7, Docker Desktop, WUD and Kuma
' Permissions: Interactive task owner with access to WUD state and Docker
' Inputs: Windowless runner and recovery script
' Outputs: Child exit code
' Logging: recovery-outcomes.log and windowless-last-output.log
' ExitCodes: Zero on success or skip, nonzero on error
' SideEffects: Waits for the worker and forwards its exit code.
' Recovery: Inspect the last scan and recovery record before retrying. Preserve slot counters.
' Example: cscript //Nologo LaunchWUDRecovery.vbs
Option Explicit
Dim shell, rc, cmd
Set shell = CreateObject("WScript.Shell")
cmd = Chr(34) & "C:\Program Files\PowerShell\7\pwsh.exe" & Chr(34) & " -NoProfile -NonInteractive -File " & Chr(34) & "D:\Docker\Compose\wud\State\Registry-Recovery\InvokeWUDConditionalRecovery.ps1" & Chr(34) & " -RunRecovery"
rc = shell.Run(cmd, 0, True)
WScript.Quit rc
