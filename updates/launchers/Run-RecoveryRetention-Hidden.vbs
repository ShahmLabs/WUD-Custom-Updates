Sub WaitForStorage()
    Dim svc, disk, quiet, busy, found, mem, low
    On Error Resume Next
    Set svc = GetObject("winmgmts:\\.\root\cimv2")
    If Err.Number <> 0 Then Exit Sub
    quiet = 0
    Do
        low = False
        For Each mem In svc.ExecQuery("SELECT AvailableMBytes, CommitLimit, CommittedBytes FROM Win32_PerfFormattedData_PerfOS_Memory")
            low = CDbl(mem.AvailableMBytes) < 4096 Or CDbl(mem.CommitLimit) - CDbl(mem.CommittedBytes) < 4294967296.0
        Next
        found = False
        For Each disk In svc.ExecQuery("SELECT Name, PercentIdleTime, AvgDiskQueueLength FROM Win32_PerfFormattedData_PerfDisk_PhysicalDisk WHERE Name LIKE '% D:%'")
            found = True
            busy = low Or CDbl(disk.PercentIdleTime) < 10 Or CDbl(disk.AvgDiskQueueLength) >= 4
            If quiet = 0 And Not busy Then Exit Sub
            If Not low And CDbl(disk.PercentIdleTime) >= 25 And CDbl(disk.AvgDiskQueueLength) <= 1 Then
                quiet = quiet + 1
            Else
                quiet = 1
            End If
        Next
        If Err.Number <> 0 Or (Not found And Not low) Or quiet >= 3 Then Exit Sub
        WScript.Sleep 17000
    Loop
End Sub
WaitForStorage
Set s = CreateObject("WScript.Shell")
WScript.Quit s.Run("""C:\Program Files\Python313\pythonw.exe"" -I -S -B -c ""import sys,subprocess as s;sys.exit(s.call(sys.argv[1:],creationflags=s.CREATE_NO_WINDOW))"" " & """C:\Program Files\PowerShell\7\pwsh.exe"" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File ""D:\Docker\Maintenance\WUD-Custom-Updates\Invoke-WUD-RecoveryRetention.ps1"" -Action Report", 0, True)
