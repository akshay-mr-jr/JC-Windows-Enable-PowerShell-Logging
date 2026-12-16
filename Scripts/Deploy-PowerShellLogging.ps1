
#requires -version 5.1
$ErrorActionPreference = "Stop"

# ============================================================
# SHIVAAMI - POWERSHELL LOGGING DEPLOYMENT
#
# Script Block Logging : Event ID 4104
# Module Logging      : Event ID 4103
# Automatic Collection: Every 5 minutes + system startup
#
# IMPORTANT:
# Default Windows permissions are retained.
# No custom ACLs are applied.
# Run through JumpCloud as SYSTEM.
# ============================================================

$BasePath = "C:\ProgramData\Shivaami\PowerShellLogging"
$LogName = "Microsoft-Windows-PowerShell/Operational"
$TaskName = "Shivaami-PowerShell-Log-Collector"

$CollectorScript = Join-Path $BasePath "Collect-PowerShellEvents.ps1"
$WatermarkFile = Join-Path $BasePath "Last-EventRecordId.txt"
$ExecutionLog = Join-Path $BasePath "Executed-PowerShell-Commands.txt"
$StatusFile = Join-Path $BasePath "PowerShell-Logging-Status.txt"
$InitialExport = Join-Path $BasePath "PowerShell-Events.txt"

$Results = New-Object System.Collections.Generic.List[string]
$DeploymentTime = Get-Date
$TestMarker = "SHIVAAMI_LOGGING_TEST_{0}" -f (Get-Date -Format "yyyyMMdd_HHmmss")

# ------------------------------------------------------------
# 1. CREATE LOG FOLDER
# ------------------------------------------------------------

if (-not (Test-Path -LiteralPath $BasePath)) {
    New-Item -Path $BasePath -ItemType Directory -Force | Out-Null
}

# No Set-Acl or custom permission configuration.
$Results.Add("Log folder: READY")
$Results.Add("Permissions: Default Windows permissions retained")

# ------------------------------------------------------------
# 2. ENABLE SCRIPT BLOCK LOGGING (4104)
# ------------------------------------------------------------

$ScriptBlockPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging"

if (-not (Test-Path $ScriptBlockPath)) {
    New-Item -Path $ScriptBlockPath -Force | Out-Null
}

New-ItemProperty -Path $ScriptBlockPath `
    -Name "EnableScriptBlockLogging" `
    -PropertyType DWord `
    -Value 1 `
    -Force | Out-Null

$Results.Add("Script Block Logging: ENABLED")

# ------------------------------------------------------------
# 3. ENABLE MODULE LOGGING (4103)
# ------------------------------------------------------------

$ModulePath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ModuleLogging"
$ModuleNamesPath = Join-Path $ModulePath "ModuleNames"

if (-not (Test-Path $ModulePath)) {
    New-Item -Path $ModulePath -Force | Out-Null
}

if (-not (Test-Path $ModuleNamesPath)) {
    New-Item -Path $ModuleNamesPath -Force | Out-Null
}

New-ItemProperty -Path $ModulePath `
    -Name "EnableModuleLogging" `
    -PropertyType DWord `
    -Value 1 `
    -Force | Out-Null

New-ItemProperty -Path $ModuleNamesPath `
    -Name "*" `
    -PropertyType String `
    -Value "*" `
    -Force | Out-Null

$Results.Add("Module Logging: ENABLED")

# ------------------------------------------------------------
# 4. ENABLE POWERSHELL OPERATIONAL EVENT LOG
# ------------------------------------------------------------

& "$env:SystemRoot\System32\wevtutil.exe" sl $LogName /e:true /ms:67108864

if ($LASTEXITCODE -ne 0) {
    throw "Unable to configure PowerShell Operational event log. Exit code: $LASTEXITCODE"
}

$Results.Add("Operational Event Log: ENABLED")
$Results.Add("Maximum Event Log Size: 64 MB")

# ------------------------------------------------------------
# 5. EXPORT INITIAL EVENT SNAPSHOT
# ------------------------------------------------------------

try {

    $RecentEvents = @(
        Get-WinEvent -FilterHashtable @{
            LogName = $LogName
            Id = 4103,4104
        } -MaxEvents 500 -ErrorAction SilentlyContinue |
        Sort-Object RecordId
    )

    $InitialLines = New-Object System.Collections.Generic.List[string]

    foreach ($Event in $RecentEvents) {

        $InitialLines.Add("============================================================")
        $InitialLines.Add("DEVICE: $env:COMPUTERNAME")
        $InitialLines.Add("TIME: $($Event.TimeCreated)")
        $InitialLines.Add("EVENT ID: $($Event.Id)")
        $InitialLines.Add("RECORD ID: $($Event.RecordId)")
        $InitialLines.Add("USER SID: $($Event.UserId)")
        $InitialLines.Add($Event.Message)
        $InitialLines.Add("")
    }

    if ($InitialLines.Count -gt 0) {

        Set-Content -LiteralPath $InitialExport `
            -Value $InitialLines -Encoding UTF8

    }
    else {

        Set-Content -LiteralPath $InitialExport `
            -Value "No existing Event ID 4103/4104 records were found." `
            -Encoding UTF8
    }

    $Results.Add("Initial Event Export: CREATED")

}
catch {

    $Results.Add("Initial Event Export: CHECK - $($_.Exception.Message)")
}

# ------------------------------------------------------------
# 6. CREATE AUTOMATIC EVENT COLLECTOR
# ------------------------------------------------------------

$CollectorCode = @'
$ErrorActionPreference = "Stop"

$BasePath = "C:\ProgramData\Shivaami\PowerShellLogging"

$WatermarkFile = Join-Path $BasePath "Last-EventRecordId.txt"
$OutputFile = Join-Path $BasePath "Executed-PowerShell-Commands.txt"
$ErrorFile = Join-Path $BasePath "Collector-Errors.txt"

$LogName = "Microsoft-Windows-PowerShell/Operational"

try {

    $LastRecordId = 0

    if (Test-Path -LiteralPath $WatermarkFile) {

        $Text = (Get-Content -LiteralPath $WatermarkFile -Raw).Trim()

        if ($Text -match '^\d+$') {
            $LastRecordId = [long]$Text
        }
    }

    # Fetch recent matching events newer than the watermark.

    $Events = @(
        Get-WinEvent -FilterHashtable @{
            LogName = $LogName
            Id = 4103,4104
        } -MaxEvents 10000 -ErrorAction SilentlyContinue |
        Where-Object {
            [long]$_.RecordId -gt $LastRecordId
        } |
        Sort-Object RecordId
    )

    if ($Events.Count -eq 0) {
        exit 0
    }

    $Lines = New-Object System.Collections.Generic.List[string]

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

        $Content = $Event.Message

        # Extract actual script block text from Event ID 4104.

        if ($Event.Id -eq 4104) {

            try {

                [xml]$EventXml = $Event.ToXml()

                $Data = $EventXml.Event.EventData.Data |
                    Where-Object {
                        $_.Name -eq "ScriptBlockText"
                    } |
                    Select-Object -First 1

                if ($Data) {
                    $Content = $Data.InnerText
                }

            }
            catch {
                # Retain the rendered event message.
            }
        }

        $Lines.Add("")
        $Lines.Add("============================================================")
        $Lines.Add("DEVICE       : $env:COMPUTERNAME")
        $Lines.Add("TIME         : $($Event.TimeCreated)")
        $Lines.Add("USER         : $User")
        $Lines.Add("EVENT ID     : $($Event.Id)")
        $Lines.Add("RECORD ID    : $($Event.RecordId)")
        $Lines.Add("============================================================")
        $Lines.Add([string]$Content)
    }

    # Write records before advancing the watermark.

    Add-Content -LiteralPath $OutputFile `
        -Value $Lines -Encoding UTF8 -ErrorAction Stop

    $Highest = (
        $Events |
        Measure-Object -Property RecordId -Maximum
    ).Maximum

    Set-Content -LiteralPath $WatermarkFile `
        -Value ([string]$Highest) `
        -Encoding ASCII -ErrorAction Stop

}
catch {

    $ErrorLine = "{0} | {1}" -f `
        (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), `
        $_.Exception.Message

    Add-Content -LiteralPath $ErrorFile `
        -Value $ErrorLine `
        -Encoding UTF8 `
        -ErrorAction SilentlyContinue

    exit 1
}
'@

Set-Content -LiteralPath $CollectorScript `
    -Value $CollectorCode -Encoding UTF8

if (-not (Test-Path -LiteralPath $ExecutionLog)) {

    New-Item -Path $ExecutionLog `
        -ItemType File -Force | Out-Null
}

# Initialize watermark at the current end of the event log.
# This prevents the collector from exporting the entire old history.

$LatestEvent = Get-WinEvent -LogName $LogName `
    -MaxEvents 1 -ErrorAction SilentlyContinue

$InitialRecordId = 0

if ($LatestEvent) {
    $InitialRecordId = [long]$LatestEvent.RecordId
}

Set-Content -LiteralPath $WatermarkFile `
    -Value ([string]$InitialRecordId) -Encoding ASCII

$Results.Add("Automatic Collector Script: CREATED")
$Results.Add("Initial Event Record ID: $InitialRecordId")

# ------------------------------------------------------------
# 7. REGISTER AUTOMATIC SCHEDULED TASK
# ------------------------------------------------------------

$PowerShellExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

$Action = New-ScheduledTaskAction `
    -Execute $PowerShellExe `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$CollectorScript`""

# Run every five minutes.

$RepeatTrigger = New-ScheduledTaskTrigger `
    -Once `
    -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes 5) `
    -RepetitionDuration (New-TimeSpan -Days 3650)

# Run after system startup.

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

$Results.Add("Scheduled Task: REGISTERED")
$Results.Add("Collection Interval: Every 5 Minutes")
$Results.Add("Startup Trigger: ENABLED")

# ------------------------------------------------------------
# 8. FUNCTIONAL VALIDATION
# ------------------------------------------------------------

$TestCommand = "Write-Output '$TestMarker'; Get-Date"

$EncodedCommand = [Convert]::ToBase64String(
    [Text.Encoding]::Unicode.GetBytes($TestCommand)
)

$TestProcess = Start-Process `
    -FilePath $PowerShellExe `
    -ArgumentList "-NoProfile -NonInteractive -EncodedCommand $EncodedCommand" `
    -Wait -PassThru -WindowStyle Hidden

Start-Sleep -Seconds 3

# Check Event ID 4104 for the controlled test marker.

$Events4104 = @(
    Get-WinEvent -FilterHashtable @{
        LogName = $LogName
        Id = 4104
    } -MaxEvents 100 -ErrorAction SilentlyContinue
)

$Event4104Pass = [bool](
    $Events4104 | Where-Object {
        $_.Message -like "*$TestMarker*"
    }
)

# Check that Event ID 4103 records are being generated.

$Events4103 = @(
    Get-WinEvent -FilterHashtable @{
        LogName = $LogName
        Id = 4103
    } -MaxEvents 100 -ErrorAction SilentlyContinue
)

$Event4103Pass = ($Events4103.Count -gt 0)

$Results.Add("Event ID 4104 Validation: $(if ($Event4104Pass) {'PASS'} else {'CHECK'})")
$Results.Add("Event ID 4103 Validation: $(if ($Event4103Pass) {'PASS'} else {'CHECK'})")
$Results.Add("Test Marker: $TestMarker")
$Results.Add("Test Process Exit Code: $($TestProcess.ExitCode)")

# Run collector immediately to export the test event.

& $PowerShellExe `
    -NoProfile `
    -NonInteractive `
    -ExecutionPolicy Bypass `
    -File $CollectorScript

# ------------------------------------------------------------
# 9. GENERATE DEPLOYMENT STATUS REPORT
# ------------------------------------------------------------

$StatusReport = @"
SHIVAAMI - POWERSHELL LOGGING STATUS
=====================================

Device: $env:COMPUTERNAME
Deployment Date: $DeploymentTime
PowerShell Version: $($PSVersionTable.PSVersion)

CONFIGURATION
-------------
Script Block Logging: Enabled
Module Logging: Enabled
Operational Event Log: Enabled
Maximum Event Log Size: 64 MB

TRANSCRIPTION
-------------
Not enabled.

AUTOMATIC EVENT COLLECTION
--------------------------
Scheduled Task: $TaskName
Collection Interval: Every 5 Minutes
Startup Trigger: Enabled
Collector Script: Collect-PowerShellEvents.ps1
Execution Records: Executed-PowerShell-Commands.txt

STORAGE
-------
Folder: $BasePath

Status Report:
PowerShell-Logging-Status.txt

Initial Event Export:
PowerShell-Events.txt

Continuous Event Export:
Executed-PowerShell-Commands.txt

Collector Errors:
Collector-Errors.txt

PERMISSIONS
-----------
Default Windows inherited permissions retained.
No custom ACLs applied.

FUNCTIONAL VALIDATION
---------------------
Event ID 4104: $(if ($Event4104Pass) {'PASS'} else {'CHECK'})
Event ID 4103: $(if ($Event4103Pass) {'PASS'} else {'CHECK'})

Test Marker: $TestMarker
Test Process Exit Code: $($TestProcess.ExitCode)

DEPLOYMENT DETAILS
------------------
$($Results -join [Environment]::NewLine)

NOTES
-----
PowerShell event logging is not a keystroke recorder.
It does not guarantee capture of every command typed or every
command outcome.

The collector reads up to the newest 10,000 matching events
per run. Review the event log and collection cadence if event
volume is unusually high.

The Windows PowerShell Operational event log remains the
primary source of recorded events.
"@

Set-Content -LiteralPath $StatusFile `
    -Value $StatusReport -Encoding UTF8

Write-Output $StatusReport

# ------------------------------------------------------------
# DEPLOYMENT COMPLETED
# ------------------------------------------------------------
