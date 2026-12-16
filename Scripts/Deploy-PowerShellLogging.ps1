
#requires -version 5.1

# ============================================================
# POWERSHELL LOGGING DEPLOYMENT
# Run as SYSTEM through JumpCloud Custom Commands
# ============================================================

$ErrorActionPreference = "Stop"

# ------------------------------------------------------------
# 1. Configuration
# ------------------------------------------------------------

$BasePath = "C:\ProgramData\Shivaami\PowerShellLogging"

$StatusFile    = Join-Path $BasePath "PowerShell-Logging-Status.txt"
$EventsFile    = Join-Path $BasePath "PowerShell-Events.txt"
$ExecutionLog  = Join-Path $BasePath "Executed-PowerShell-Commands.txt"
$CollectorScript = Join-Path $BasePath "Collect-PowerShellEvents.ps1"
$WatermarkFile = Join-Path $BasePath "Last-EventRecordId.txt"
$CollectorErrorLog = Join-Path $BasePath "Collector-Errors.txt"

$TaskName = "Shivaami-PowerShell-Log-Collector"
$LogName  = "Microsoft-Windows-PowerShell/Operational"

$PowerShellExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

$StartTime = Get-Date
$DeploymentDate = Get-Date -Format "MM/dd/yyyy HH:mm:ss"

$Results = @()

# ------------------------------------------------------------
# 2. Create protected logging directory
# ------------------------------------------------------------

if (-not (Test-Path $BasePath)) {
    New-Item -Path $BasePath -ItemType Directory -Force | Out-Null
}

# ------------------------------------------------------------
# 3. Enable Script Block Logging
# ------------------------------------------------------------

$ScriptBlockKey = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging"

if (-not (Test-Path $ScriptBlockKey)) {
    New-Item -Path $ScriptBlockKey -Force | Out-Null
}

New-ItemProperty `
    -Path $ScriptBlockKey `
    -Name "EnableScriptBlockLogging" `
    -Value 1 `
    -PropertyType DWord `
    -Force | Out-Null

$ScriptBlockEnabled = (
    (Get-ItemProperty -Path $ScriptBlockKey -Name "EnableScriptBlockLogging").EnableScriptBlockLogging -eq 1
)

$Results += "Script Block Logging: $ScriptBlockEnabled"

# ------------------------------------------------------------
# 4. Enable Module Logging
# ------------------------------------------------------------

$ModuleKey = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ModuleLogging"
$ModuleNamesKey = Join-Path $ModuleKey "ModuleNames"

if (-not (Test-Path $ModuleKey)) {
    New-Item -Path $ModuleKey -Force | Out-Null
}

if (-not (Test-Path $ModuleNamesKey)) {
    New-Item -Path $ModuleNamesKey -Force | Out-Null
}

New-ItemProperty `
    -Path $ModuleKey `
    -Name "EnableModuleLogging" `
    -Value 1 `
    -PropertyType DWord `
    -Force | Out-Null

New-ItemProperty `
    -Path $ModuleNamesKey `
    -Name "*" `
    -Value "*" `
    -PropertyType String `
    -Force | Out-Null

$ModuleEnabled = (
    (Get-ItemProperty -Path $ModuleKey -Name "EnableModuleLogging").EnableModuleLogging -eq 1
)

$Results += "Module Logging: $ModuleEnabled"

# ------------------------------------------------------------
# 5. Enable PowerShell Operational Event Log
# ------------------------------------------------------------

& wevtutil.exe sl $LogName /e:true /ms:67108864

if ($LASTEXITCODE -ne 0) {
    throw "Unable to enable or configure the PowerShell Operational event log."
}

$EventLogEnabled = $true

$Results += "PowerShell Operational Event Log: $EventLogEnabled"
$Results += "Event Log Maximum Size: 64 MB"

# ------------------------------------------------------------
# 6. Functional validation - Event IDs 4103 and 4104
# ------------------------------------------------------------

$Marker = "SHIVAAMI_LOGGING_TEST_" + (Get-Date -Format "yyyyMMdd_HHmmss")

$TestCode = '$Marker = "' + $Marker + '"; Write-Output $Marker; Get-Process | Select-Object -First 1 | Out-Null'

$EncodedTestCode = [Convert]::ToBase64String(
    [System.Text.Encoding]::Unicode.GetBytes($TestCode)
)

$TestProcess = Start-Process `
    -FilePath $PowerShellExe `
    -ArgumentList "-NoProfile -NonInteractive -EncodedCommand $EncodedTestCode" `
    -Wait `
    -PassThru `
    -WindowStyle Hidden

$TestExitCode = $TestProcess.ExitCode

$Event4104Found = $false
$Event4103Found = $false

# Allow time for the events to be written
for ($i = 0; $i -lt 15; $i++) {

    Start-Sleep -Seconds 2

    $ValidationEvents = @(
        Get-WinEvent -FilterHashtable @{
            LogName   = $LogName
            Id        = 4103,4104
            StartTime = $StartTime
        } -ErrorAction SilentlyContinue
    )

    $Event4104Found = [bool](
        $ValidationEvents |
        Where-Object {
            $_.Id -eq 4104 -and $_.Message -like "*$Marker*"
        } |
        Select-Object -First 1
    )

    $Event4103Found = [bool](
        $ValidationEvents |
        Where-Object {
            $_.Id -eq 4103
        } |
        Select-Object -First 1
    )

    if ($Event4104Found -and $Event4103Found) {
        break
    }
}

$Results += "Event ID 4104 Validation: $(if ($Event4104Found) {'PASS'} else {'FAIL'})"
$Results += "Event ID 4103 Validation: $(if ($Event4103Found) {'PASS'} else {'FAIL'})"

# ------------------------------------------------------------
# 7. Export initial event snapshot
# ------------------------------------------------------------

$InitialEvents = @(
    Get-WinEvent -FilterHashtable @{
        LogName = $LogName
        Id      = 4103,4104
    } -MaxEvents 500 -ErrorAction SilentlyContinue |
    Sort-Object RecordId
)

$InitialExport = @()

foreach ($Event in $InitialEvents) {

    $User = "Unknown"

    if ($Event.UserId) {
        try {
            $User = $Event.UserId.Translate(
                [System.Security.Principal.NTAccount]
            ).Value
        }
        catch {
            $User = $Event.UserId.Value
        }
    }

    $InitialExport += @"

============================================================
DEVICE       : $env:COMPUTERNAME
TIME         : $($Event.TimeCreated)
USER         : $User
EVENT ID     : $($Event.Id)
RECORD ID    : $($Event.RecordId)
============================================================

$($Event.Message)

"@
}

if ($InitialExport.Count -gt 0) {
    [System.IO.File]::WriteAllText(
        $EventsFile,
        ($InitialExport -join "`r`n"),
        [System.Text.Encoding]::UTF8
    )
}
else {
    Set-Content -Path $EventsFile -Value "No PowerShell events available at deployment time." -Encoding UTF8
}

# Create execution log
if (-not (Test-Path $ExecutionLog)) {
    Set-Content -Path $ExecutionLog -Value "SHIVAAMI - EXECUTED POWERSHELL COMMANDS`r`n" -Encoding UTF8
}

# Initialize watermark to the highest record ID in the initial snapshot.
# This prevents the collector from re-exporting old events.
$InitialWatermark = 0

if ($InitialEvents.Count -gt 0) {
    $InitialWatermark = [long](
        ($InitialEvents | Measure-Object -Property RecordId -Maximum).Maximum
    )
}

Set-Content -Path $WatermarkFile -Value $InitialWatermark -Encoding ASCII

$Results += "Initial Event Snapshot: Exported"
$Results += "Initial Events Exported: $($InitialEvents.Count)"

# ------------------------------------------------------------
# 8. Create automatic event collector script
# ------------------------------------------------------------

$CollectorCode = @'
$ErrorActionPreference = "Stop"

$BasePath = "C:\ProgramData\Shivaami\PowerShellLogging"

$WatermarkFile = Join-Path $BasePath "Last-EventRecordId.txt"
$OutputFile = Join-Path $BasePath "Executed-PowerShell-Commands.txt"
$ErrorLog = Join-Path $BasePath "Collector-Errors.txt"

$LogName = "Microsoft-Windows-PowerShell/Operational"

try {

    $LastRecordId = 0

    if (Test-Path $WatermarkFile) {
        $WatermarkContent = Get-Content $WatermarkFile -Raw
        if (-not [string]::IsNullOrWhiteSpace($WatermarkContent)) {
            $LastRecordId = [long]$WatermarkContent.Trim()
        }
    }

    # Retrieve only new 4103 and 4104 events.
    $XPath = "*[System[(EventID=4103 or EventID=4104) and EventRecordID > $LastRecordId]]"

    try {
        $Events = @(
            Get-WinEvent -LogName $LogName -FilterXPath $XPath -ErrorAction Stop |
            Sort-Object RecordId
        )
    }
    catch {
        if ($_.Exception.Message -match "No events were found") {
            exit 0
        }
        throw
    }

    if ($Events.Count -eq 0) {
        exit 0
    }

    $Records = New-Object System.Collections.Generic.List[string]

    foreach ($Event in $Events) {

        $User = "Unknown"

        if ($Event.UserId) {
            try {
                $User = $Event.UserId.Translate(
                    [System.Security.Principal.NTAccount]
                ).Value
            }
            catch {
                $User = $Event.UserId.Value
            }
        }

        $EventContent = $Event.Message
        $FragmentNumber = ""
        $FragmentTotal = ""

        if ($Event.Id -eq 4104) {

            [xml]$Xml = $Event.ToXml()

            foreach ($Data in @($Xml.Event.EventData.Data)) {

                if ($Data.Name -eq "ScriptBlockText") {
                    $EventContent = $Data.InnerText
                }

                if ($Data.Name -eq "MessageNumber") {
                    $FragmentNumber = $Data.InnerText
                }

                if ($Data.Name -eq "MessageTotal") {
                    $FragmentTotal = $Data.InnerText
                }
            }
        }

        $Record = @"

============================================================
DEVICE       : $env:COMPUTERNAME
TIME         : $($Event.TimeCreated)
USER         : $User
EVENT ID     : $($Event.Id)
RECORD ID    : $($Event.RecordId)
FRAGMENT     : $FragmentNumber / $FragmentTotal
============================================================

$EventContent

"@

        $Records.Add($Record)
    }

    # Write the complete batch before updating the watermark.
    $Batch = $Records -join "`r`n"

    [System.IO.File]::AppendAllText(
        $OutputFile,
        $Batch,
        [System.Text.Encoding]::UTF8
    )

    # Advance watermark only after successful export.
    $HighestRecordId = [long](
        ($Events | Measure-Object -Property RecordId -Maximum).Maximum
    )

    $TempWatermark = "$WatermarkFile.tmp"

    [System.IO.File]::WriteAllText(
        $TempWatermark,
        [string]$HighestRecordId,
        [System.Text.Encoding]::ASCII
    )

    Move-Item -Path $TempWatermark -Destination $WatermarkFile -Force

}
catch {

    $ErrorMessage = @"

============================================================
COLLECTOR ERROR
TIME  : $(Get-Date)
DEVICE: $env:COMPUTERNAME
ERROR : $($_.Exception.Message)
============================================================

"@

    try {
        [System.IO.File]::AppendAllText(
            $ErrorLog,
            $ErrorMessage,
            [System.Text.Encoding]::UTF8
        )
    }
    catch {
        # Do not advance the watermark if collection fails.
    }

    exit 1
}
'@

Set-Content `
    -Path $CollectorScript `
    -Value $CollectorCode `
    -Encoding UTF8

# ------------------------------------------------------------
# 9. Apply protected permissions
# ------------------------------------------------------------

# SYSTEM: Full Control
# Administrators: Full Control
# Standard Users: Read and Execute only

& icacls.exe $BasePath /inheritance:r `
    /grant:r `
    "*S-1-5-18:(OI)(CI)F" `
    "*S-1-5-32-544:(OI)(CI)F" `
    "*S-1-5-32-545:(OI)(CI)RX" `
    /T /C | Out-Null

if ($LASTEXITCODE -ne 0) {
    throw "Unable to apply the required logging folder permissions."
}

# ------------------------------------------------------------
# 10. Register automatic collector scheduled task
# ------------------------------------------------------------

$Action = New-ScheduledTaskAction `
    -Execute $PowerShellExe `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$CollectorScript`""

# Run every five minutes
$RepeatTrigger = New-ScheduledTaskTrigger `
    -Once `
    -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes 5) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

# Also run after system startup
$StartupTrigger = New-ScheduledTaskTrigger -AtStartup

$Principal = New-ScheduledTaskPrincipal `
    -UserId "SYSTEM" `
    -LogonType ServiceAccount `
    -RunLevel Highest

$Settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $Action `
    -Trigger @($RepeatTrigger, $StartupTrigger) `
    -Principal $Principal `
    -Settings $Settings `
    -Force | Out-Null

# Start initial collection
Start-ScheduledTask -TaskName $TaskName

$Results += "Automatic Event Collection: CONFIGURED"
$Results += "Collection Interval: Every 5 Minutes"
$Results += "Collector Task: $TaskName"

# ------------------------------------------------------------
# 11. Create deployment status report
# ------------------------------------------------------------

$StatusReport = @"
SHIVAAMI - POWERSHELL LOGGING STATUS
=====================================

Device: $env:COMPUTERNAME
Deployment Date: $DeploymentDate
PowerShell Version: $($PSVersionTable.PSVersion)

CONFIGURATION
-------------

Script Block Logging: $ScriptBlockEnabled
Module Logging: $ModuleEnabled
Operational Event Log: $EventLogEnabled
Event Log Maximum Size: 64 MB

TRANSCRIPTION
-------------

Not enabled.
Reason: Protected log storage requirement.

FUNCTIONAL VALIDATION
---------------------

Event ID 4104: $(if ($Event4104Found) {'PASS'} else {'FAIL'})
Event ID 4103: $(if ($Event4103Found) {'PASS'} else {'FAIL'})

Test Marker: $Marker
Test Process Exit Code: $TestExitCode

INITIAL EVENT SNAPSHOT
----------------------

File: PowerShell-Events.txt
Events Exported: $($InitialEvents.Count)

AUTOMATIC EVENT COLLECTION
--------------------------

Scheduled Task: $TaskName
Collection Interval: Every 5 Minutes
Collector Script: Collect-PowerShellEvents.ps1
Execution Records: Executed-PowerShell-Commands.txt
Watermark File: Last-EventRecordId.txt
Collector Error Log: Collector-Errors.txt

STORAGE
-------

Folder: $BasePath
Status Report: PowerShell-Logging-Status.txt
Initial Event Export: PowerShell-Events.txt
Continuous Event Export: Executed-PowerShell-Commands.txt

PERMISSIONS
-----------

SYSTEM: Full Control
Administrators: Full Control
Standard Users: Read and Execute

DEPLOYMENT RESULT
-----------------

PowerShell Logging Deployment Completed.
"@

Set-Content -Path $StatusFile -Value $StatusReport -Encoding UTF8

# Reapply permissions so the status report also receives the protected ACL.
& icacls.exe $BasePath /inheritance:r `
    /grant:r `
    "*S-1-5-18:(OI)(CI)F" `
    "*S-1-5-32-544:(OI)(CI)F" `
    "*S-1-5-32-545:(OI)(CI)RX" `
    /T /C | Out-Null

if ($LASTEXITCODE -ne 0) {
    throw "Unable to confirm the final logging folder permissions."
}

# ------------------------------------------------------------
# 12. Return deployment output to JumpCloud
# ------------------------------------------------------------

Write-Output $StatusReport
