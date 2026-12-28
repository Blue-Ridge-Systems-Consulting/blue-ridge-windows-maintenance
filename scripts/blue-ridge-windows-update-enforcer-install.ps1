<#
.SYNOPSIS
Monthly update enforcement using built-in Windows Update components
.EXAMPLE
.\scripts\blue-ridge-windows-update-enforcer-install.ps1 -WhatIf
.DESCRIPTION
Blue Ridge Windows Update Enforcer

Purpose:
- Force Windows to check for and install pending software updates
- Retry once if updates fail
- Report remaining failures after retry
- Default to no reboot. Optional restart requires an idle maintenance window
- Schedule monthly run on the 3rd Sunday at the selected start hour

Schedule:
- Third Sunday of every month
- the selected start hour
- Runs as SYSTEM

Notes:
- Uses built-in Windows Update COM objects
- Does not require PSWindowsUpdate or external modules
- Does not disable services
- Does not reset Windows Update components
- Does not install drivers intentionally
#>

#requires -RunAsAdministrator
#requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Never','Required','AfterInstall')][string]$RebootPolicy='Never',
    [ValidateRange(0,23)][int]$WindowStartHour=2,
    [ValidateRange(1,12)][int]$WindowHours=2,
    [switch]$NoReboot
)
if ($NoReboot) { $RebootPolicy='Never' }
if (!$PSCmdlet.ShouldProcess('Monthly update task',"Install runner with reboot policy $RebootPolicy")) { return }
$ErrorActionPreference = "Stop"

$BRRoot       = "C:\ProgramData\BlueRidge"
$LogDir       = "$BRRoot\Logs"
$UpdateScript = "$BRRoot\br-windows-update-enforcer.ps1"
$SetupLog     = "$LogDir\windows-update-enforcer-setup.log"
$TaskName     = "Blue Ridge Monthly Windows Update Enforcer"

New-Item -ItemType Directory -Force -Path $BRRoot, $LogDir | Out-Null

function Write-BRLog {
    param([string]$Message)

    $stamp = Get-Date -Format "yyyy-MM-dd hh:mm:ss tt"
    $line = "[$stamp] $Message"

    Write-Host $line
    Add-Content -Path $SetupLog -Value $line
}

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdmin)) {
    Write-Host "Run this from PowerShell as Administrator."
    exit 1
}

Write-BRLog "=== Blue Ridge Windows Update Enforcer installer started ==="

# ------------------------------------------------------------
# Write the actual monthly update script
# ------------------------------------------------------------

$UpdateScriptContent = @'
#requires -RunAsAdministrator
#requires -Version 5.1
$ErrorActionPreference = "Continue"

$BRRoot  = "C:\ProgramData\BlueRidge"
$LogDir  = "$BRRoot\Logs"
$LogFile = "$LogDir\windows-update-enforcer.log"

New-Item -ItemType Directory -Force -Path $BRRoot, $LogDir | Out-Null

function Write-BRLog {
    param([string]$Message)

    $stamp = Get-Date -Format "yyyy-MM-dd hh:mm:ss tt"
    $line = "[$stamp] $Message"

    Write-Host $line
    Add-Content -Path $LogFile -Value $line
}

function Start-UpdateServices {
    Write-BRLog "Starting Windows Update related services."

    $Services = @(
        "wuauserv",
        "bits",
        "cryptsvc",
        "msiserver"
    )

    foreach ($Svc in $Services) {
        try {
            Start-Service -Name $Svc -ErrorAction Stop
            Write-BRLog "Service checked/started: $Svc"
        } catch {
            Write-BRLog "Could not start service $Svc : $($_.Exception.Message)"
            throw
        }
    }
}

function Get-PendingUpdates {
    Write-BRLog "Searching for pending Windows software updates."

    try {
        $Session = New-Object -ComObject Microsoft.Update.Session
        $Searcher = $Session.CreateUpdateSearcher()

        # Software updates only. Do not intentionally pull driver updates here.
        $SearchResult = $Searcher.Search("IsInstalled=0 and IsHidden=0 and Type='Software'")

        return ,$SearchResult.Updates
    } catch {
        Write-BRLog "Windows Update search failed: $($_.Exception.Message)"
        return $null
    }
}

function Install-PendingUpdates {
    param(
        [string]$PassName
    )

    $InstalledCount = 0
    $FailedCount = 0
    $RebootRequired = $false

    Write-BRLog "=== Update install pass started: $PassName ==="

    $Updates = Get-PendingUpdates

    if ($null -eq $Updates) {
        Write-BRLog "Update search failed on pass: $PassName"
        return @{
            InstalledCount = 0
            FailedCount = 1
            RebootRequired = $false
        }
    }

    if ($Updates.Count -eq 0) {
        Write-BRLog "No pending software updates found on pass: $PassName"
        return @{
            InstalledCount = 0
            FailedCount = 0
            RebootRequired = $false
        }
    }

    Write-BRLog "Pending software updates found: $($Updates.Count)"

    $UpdateCollection = New-Object -ComObject Microsoft.Update.UpdateColl

    for ($i = 0; $i -lt $Updates.Count; $i++) {
        $Update = $Updates.Item($i)

        try {
            Write-BRLog "Preparing update: $($Update.Title)"

            if (-not $Update.EulaAccepted) {
                $Update.AcceptEula()
                Write-BRLog "Accepted EULA for: $($Update.Title)"
            }

            [void]$UpdateCollection.Add($Update)
        } catch {
            Write-BRLog "Could not prepare update: $($Update.Title) : $($_.Exception.Message)"
            $FailedCount++
        }
    }

    if ($UpdateCollection.Count -eq 0) {
        Write-BRLog "No updates were prepared successfully on pass: $PassName"
        return @{
            InstalledCount = 0
            FailedCount = $FailedCount
            RebootRequired = $false
        }
    }

    try {
        Write-BRLog "Downloading prepared updates: $($UpdateCollection.Count)"

        $Session = New-Object -ComObject Microsoft.Update.Session
        $Downloader = $Session.CreateUpdateDownloader()
        $Downloader.Updates = $UpdateCollection

        $DownloadResult = $Downloader.Download()
        Write-BRLog "Download result code: $($DownloadResult.ResultCode)"

        $DownloadedCollection = New-Object -ComObject Microsoft.Update.UpdateColl
        for ($i = 0; $i -lt $UpdateCollection.Count; $i++) {
            $Update = $UpdateCollection.Item($i)
            $ItemDownloadResult = $DownloadResult.GetUpdateResult($i)
            if ($Update.IsDownloaded -and ($ItemDownloadResult.ResultCode -eq 2 -or $ItemDownloadResult.ResultCode -eq 3)) {
                [void]$DownloadedCollection.Add($Update)
            } else {
                $FailedCount++
                Write-BRLog "Update did not download: $($Update.Title) | ResultCode: $($ItemDownloadResult.ResultCode) | HResult: $($ItemDownloadResult.HResult)"
            }
        }

        if ($DownloadedCollection.Count -eq 0) {
            Write-BRLog "No updates downloaded successfully on pass: $PassName"
            return @{
                InstalledCount = 0
                FailedCount = $FailedCount
                RebootRequired = $false
            }
        }
    } catch {
        Write-BRLog "Download failed on pass $PassName : $($_.Exception.Message)"
        return @{
            InstalledCount = 0
            FailedCount = $UpdateCollection.Count
            RebootRequired = $false
        }
    }

    try {
        Write-BRLog "Installing downloaded updates: $($DownloadedCollection.Count)"

        $Session = New-Object -ComObject Microsoft.Update.Session
        $Installer = $Session.CreateUpdateInstaller()
        $Installer.Updates = $DownloadedCollection

        $InstallResult = $Installer.Install()

        Write-BRLog "Install result code: $($InstallResult.ResultCode)"
        Write-BRLog "Install reboot required: $($InstallResult.RebootRequired)"

        if ($InstallResult.RebootRequired) {
            $RebootRequired = $true
        }

        for ($i = 0; $i -lt $DownloadedCollection.Count; $i++) {
            $Update = $DownloadedCollection.Item($i)
            $UpdateResult = $InstallResult.GetUpdateResult($i)

            # ResultCode values commonly map like:
            # 2 = Succeeded
            # 3 = SucceededWithErrors
            # 4 = Failed
            # 5 = Aborted

            if ($UpdateResult.ResultCode -eq 2) {
                $InstalledCount++
                Write-BRLog "Installed: $($Update.Title) | ResultCode: $($UpdateResult.ResultCode)"
            } else {
                $FailedCount++
                Write-BRLog "Update failed or did not install: $($Update.Title) | ResultCode: $($UpdateResult.ResultCode) | HResult: $($UpdateResult.HResult)"
            }
        }
    } catch {
        Write-BRLog "Install failed on pass $PassName : $($_.Exception.Message)"
        $FailedCount += $DownloadedCollection.Count
    }

    Write-BRLog "=== Update install pass completed: $PassName | Installed: $InstalledCount | Failed: $FailedCount | RebootRequired: $RebootRequired ==="

    return @{
        InstalledCount = $InstalledCount
        FailedCount = $FailedCount
        RebootRequired = $RebootRequired
    }
}

function Test-PendingReboot {
    try {
        if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
            return $true
        }

        if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") {
            return $true
        }

        $PendingFileRename = Get-ItemProperty `
            -Path "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager" `
            -Name "PendingFileRenameOperations" `
            -ErrorAction SilentlyContinue

        if ($PendingFileRename) {
            return $true
        }
    } catch {
        Write-BRLog "Pending reboot check issue: $($_.Exception.Message)"
    }

    return $false
}

Write-BRLog "=== Blue Ridge Windows Update Enforcer started ==="

Start-UpdateServices

$TotalInstalled = 0
$TotalFailed = 0
$NeedsReboot = $false

$Pass1 = Install-PendingUpdates -PassName "First pass"

$TotalInstalled += $Pass1.InstalledCount
$TotalFailed += $Pass1.FailedCount

if ($Pass1.RebootRequired) {
    $NeedsReboot = $true
}

if ($Pass1.FailedCount -gt 0) {
    Write-BRLog "Some updates failed on first pass. Running one retry pass."

    $Pass2 = Install-PendingUpdates -PassName "Second pass retry"

    $TotalInstalled += $Pass2.InstalledCount
    $TotalFailed = $Pass2.FailedCount

    if ($Pass2.RebootRequired) {
        $NeedsReboot = $true
    }
} else {
    Write-BRLog "No failed updates reported on first pass. Skipping retry pass."
}

if (Test-PendingReboot) {
    Write-BRLog "Pending reboot detected."
    $NeedsReboot = $true
}

Write-BRLog "Update run summary: Installed=$TotalInstalled FailedOrSkipped=$TotalFailed RebootNeeded=$NeedsReboot"

function Test-RebootWindow {
    param([string]$Policy,[bool]$Required,[int]$Installed,[datetime]$Now,[int]$Start,[int]$Hours)
    $elapsed = ($Now.TimeOfDay.TotalMinutes - 60*$Start + 1440) % 1440
    return ($elapsed -lt 60*$Hours -and ($Policy -eq 'Required' -and $Required -or
        $Policy -eq 'AfterInstall' -and ($Required -or $Installed -gt 0)))
}
function Invoke-UpdateRestart {
    param([string]$Policy,[bool]$Required,[int]$Installed,[datetime]$Now,
        [int]$Start,[int]$Hours,[Parameter(Mandatory)][scriptblock]$Restart)
    if (!(Test-RebootWindow $Policy $Required $Installed $Now $Start $Hours)) {
        Write-BRLog 'No restart requested under current policy and window.'
        return
    }
    $sessions = @(Get-CimInstance Win32_LogonSession -ErrorAction Stop |
        Where-Object { $_.LogonType -in 2,7,10,11,12,13 })
    if ($sessions.Count) {
        Write-BRLog 'Interactive logons present. Restart deferred.'
        return
    }
    Write-BRLog 'Requesting non-forced restart during approved window.'
    & $Restart
}
Invoke-UpdateRestart '__POLICY__' $NeedsReboot $TotalInstalled (Get-Date) __START__ __HOURS__ -Restart {
    shutdown.exe /r /t 0
    if ($LASTEXITCODE -ne 0) { throw "Restart request failed ($LASTEXITCODE)" }
}
if ($TotalFailed -gt 0) { exit 1 }

Write-BRLog "=== Blue Ridge Windows Update Enforcer completed ==="
'@

$UpdateScriptContent = $UpdateScriptContent.Replace('__POLICY__',$RebootPolicy).Replace('__START__',"$WindowStartHour").Replace('__HOURS__',"$WindowHours")
[void][scriptblock]::Create($UpdateScriptContent)
$previous = @(Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object TaskName -eq $TaskName)
$archive = Join-Path $BRRoot ("Before-" + [guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $archive -ErrorAction Stop | Out-Null
if ($previous.Count) {
    $xml = Export-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction Stop
    if (!$xml) { throw 'Task export failed' }
    $xml | Set-Content (Join-Path $archive 'task.xml') -Encoding Unicode -ErrorAction Stop
}
if (Test-Path -LiteralPath $UpdateScript) { Copy-Item -LiteralPath $UpdateScript -Destination $archive -ErrorAction Stop }
Write-BRLog "Previous task and runner, if present: $archive"
function Install-UpdateRunner {
    param([string]$Path, [string]$Content, [scriptblock]$Register)
    $ErrorActionPreference = 'Stop'
    $temporary = "$Path.$([guid]::NewGuid()).new"
    $rollback = "$temporary.previous"
    $existing = [IO.File]::Exists($Path)
    try {
        [IO.File]::WriteAllText($temporary, $Content, [Text.Encoding]::UTF8)
        if ($existing) { [IO.File]::Replace($temporary, $Path, $rollback) }
        else { [IO.File]::Move($temporary, $Path) }
        try {
            & $Register
        } catch {
            if ($existing) { [IO.File]::Replace($rollback, $Path, $temporary) }
            else { [IO.File]::Delete($Path) }
            throw
        }
        if ($existing) { [IO.File]::Delete($rollback) }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

Install-UpdateRunner -Path $UpdateScript -Content $UpdateScriptContent -Register {
    $TaskCommand = "PowerShell.exe -NoProfile -ExecutionPolicy Bypass -File `"$UpdateScript`""

    schtasks.exe `
        /Create `
        /TN $TaskName `
        /TR $TaskCommand `
        /SC MONTHLY `
        /MO THIRD `
        /D SUN `
        /ST ("{0:00}:00" -f $WindowStartHour) `
        /RU SYSTEM `
        /RL HIGHEST `
        /F | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Scheduled task registration failed ($LASTEXITCODE)" }
}
Write-BRLog "Scheduled task and runner installed: $TaskName"

Write-BRLog "=== Blue Ridge Windows Update Enforcer installer completed ==="

Write-Host ""
Write-Host "============================================================"
Write-Host "Blue Ridge Windows Update Enforcer installed."
Write-Host ""
Write-Host "Scheduled task:"
Write-Host "    $TaskName"
Write-Host ""
Write-Host "Schedule:"
Write-Host "    3rd Sunday of every month at the selected start hour"
Write-Host ""
Write-Host "Update script:"
Write-Host "    $UpdateScript"
Write-Host ""
Write-Host "Logs:"
Write-Host "    $SetupLog"
Write-Host "    $LogDir\windows-update-enforcer.log"
Write-Host ""
Write-Host "Verify task:"
Write-Host "    schtasks /Query /TN `"$TaskName`" /V /FO LIST"
Write-Host ""
Write-Host "Run manually:"
Write-Host "    PowerShell.exe -NoProfile -ExecutionPolicy Bypass -File `"$UpdateScript`""
Write-Host "============================================================"
