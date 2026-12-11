' Double-click to repair. Read state\service-recovery\latest.log for the result.
Option Explicit
Dim fs, root, shell, powershell, conhost, script, args, checkArg, command
Dim env, receipt, file, detail, rc, child, report, folder, reserved
Set fs = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")
root = fs.GetParentFolderName(WScript.ScriptFullName)
script = fs.BuildPath(root, "recover-services.ps1")
powershell = shell.ExpandEnvironmentStrings("%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe")
conhost = shell.ExpandEnvironmentStrings("%SystemRoot%\System32\conhost.exe")
If WScript.Arguments.Named.Exists("check") Then checkArg = " -CheckOnly"
rc = 2
On Error Resume Next
If Not fs.FileExists(script) Then
    detail = "Missing recover-services.ps1 beside the launcher."
Else
    ' conhost can exit zero after a nonzero child exit. Reserve a receipt per run.
    receipt = fs.BuildPath(fs.GetSpecialFolder(2).Path, "mihomo-recovery-" & fs.GetTempName)
    Set file = fs.CreateTextFile(receipt, False)
    If Err.Number = 0 Then
        reserved = True
        file.Close
    End If
    If Err.Number = 0 Then
        Set env = shell.Environment("PROCESS")
        env("MIHOMO_RECOVERY_SCRIPT") = script
        env("MIHOMO_RECOVERY_RECEIPT") = receipt
        command = "$ErrorActionPreference='Stop'; $result=2; try { & $env:MIHOMO_RECOVERY_SCRIPT" & checkArg & _
                  "; $result=$LASTEXITCODE } finally { [IO.File]::WriteAllText($env:MIHOMO_RECOVERY_RECEIPT,[string]$result) }"
        args = """" & conhost & """ --headless """ & powershell & """ -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command """ & command & """"
        child = shell.Run(args, 0, True)
    End If
    If Err.Number <> 0 Then
        detail = "Windows could not run recovery. " & Err.Description
        Err.Clear
    Else
        Set file = fs.OpenTextFile(receipt, 1)
        child = ""
        If Err.Number = 0 Then
            If Not file.AtEndOfStream Then child = Trim(file.ReadAll)
            file.Close
        End If
        Select Case child
            Case "0", "1", "2", "3"
                rc = CInt(child)
            Case Else
                detail = "The recovery process did not return a result."
        End Select
    End If
    If reserved Then fs.DeleteFile receipt, True
End If
If Len(detail) > 0 Then
    Err.Clear
    folder = fs.BuildPath(root, "state")
    If Not fs.FolderExists(folder) Then fs.CreateFolder folder
    folder = fs.BuildPath(folder, "service-recovery")
    If Not fs.FolderExists(folder) Then fs.CreateFolder folder
    Set report = fs.CreateTextFile(fs.BuildPath(folder, "launcher-error.log"), True, True)
    report.WriteLine Now & " ERROR - " & detail
    report.Close
End If
WScript.Quit rc
