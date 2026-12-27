<#
.SYNOPSIS
Installs recurring maintenance. Remote access and support account creation require separate switches.
.EXAMPLE
.\scripts\blue-ridge-win11-standard-maintenance.ps1 -WhatIf
.DESCRIPTION
Blue Ridge Windows 11 Standard Maintenance Baseline

Purpose:
- Safe Windows 11 tune-up for student, home, and light business PCs
- Does not aggressively disable services
- Does not remove applications
- Does not delete user documents, Downloads, Desktop files, bookmarks, passwords, extensions, or browser profiles
- Optional support account, SSH and RDP require explicit selection
- Creates a scheduled maintenance task that runs Tuesday and Friday at 2:00 AM
- Keeps minimal maintenance logs only, not full system or user inventory

Recommended use:
1. Upgrade Windows 11 Home to Pro if RDP hosting is needed
2. Reboot
3. Run this script elevated
4. Use -CreateSupportAccount only when a new local administrator is approved
5. Reboot
6. Test SSH and RDP
#>

#requires -RunAsAdministrator
#requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param([switch]$CreateSupportAccount,[switch]$EnableRdp,[switch]$InstallOpenSSH,
    [string[]]$ManagementAddress,[switch]$ApplyPowerSettings,[switch]$TuneDefender)
if (!$PSCmdlet.ShouldProcess('Workstation','Install maintenance task and run initial cleanup and repair')) { return }
$ErrorActionPreference = 'Stop'
if ($EnableRdp -or $InstallOpenSSH) {
    if (!$ManagementAddress) { throw 'Supply explicit management IP addresses or CIDR ranges' }
    foreach ($entry in $ManagementAddress) {
        $parts = $entry.Split('/')
        $ip = [ipaddress]::None
        if ($parts.Count -gt 2 -or ![ipaddress]::TryParse($parts[0],[ref]$ip) -or
            ($parts.Count -eq 2 -and ($parts[1] -notmatch '^[1-9][0-9]{0,2}$' -or [int]$parts[1] -gt 8*$ip.GetAddressBytes().Length))) {
            throw 'Invalid management IP address or prefix'
        }
    }
}
function Set-ManagementRule {
    param([string]$Name,[int]$Port)
    $rule = Get-NetFirewallRule -Name $Name -ErrorAction SilentlyContinue
    $scope = @{Direction='Inbound';Action='Allow';Protocol='TCP';LocalPort=$Port
        Profile=@('Domain','Private');RemoteAddress=$ManagementAddress;Enabled='True';ErrorAction='Stop'}
    if ($rule) { Set-NetFirewallRule -Name $Name @scope }
    else { New-NetFirewallRule -Name $Name -DisplayName $Name @scope | Out-Null }
    Write-Warning 'Review other effective firewall rules separately. Independent allow rules are cumulative.'
}


# ------------------------------------------------------------
# Blue Ridge paths and settings
# ------------------------------------------------------------

$BRRoot      = "C:\ProgramData\BlueRidge"
$LogDir      = "$BRRoot\Logs"
$MaintScript = "$BRRoot\br-maintenance.ps1"
$SetupLog    = "$LogDir\setup.log"
$TaskName    = "Blue Ridge Twice Weekly Maintenance"
$BRUser      = "Blue-Ridge"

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

$OperatingSystem = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
if (-not $OperatingSystem -or $OperatingSystem.ProductType -ne 1 -or [version]$OperatingSystem.Version -lt [version]"10.0.22000.0") {
    Write-Host "This baseline supports Windows 11 workstations only."
    exit 1
}

Write-BRLog "=== Blue Ridge Windows 11 Standard Maintenance Baseline started ==="

# ------------------------------------------------------------
# Create Blue-Ridge local admin user
# ------------------------------------------------------------

if ($CreateSupportAccount) {
Write-BRLog "Checking local admin account: $BRUser"

$existingUser = Get-LocalUser -Name $BRUser -ErrorAction SilentlyContinue

$wasPresent = $null -ne $existingUser
if (-not $existingUser) {
    Write-Host "Enter a strong password for the new $BRUser support account."
    $supportPassword = Read-Host "Password" -AsSecureString
    if (-not $supportPassword -or $supportPassword.Length -eq 0) {
        Write-BRLog "No password supplied. Refusing to create a passwordless administrator account."
        Write-Host "No password supplied. No support account or remote access was configured."
        exit 1
    }
    Write-BRLog "Creating local user $BRUser with an administrator-supplied password."
    try {
        New-LocalUser `
            -Name $BRUser `
            -Password $supportPassword `
            -Description "Blue Ridge Systems local admin account" `
            -ErrorAction Stop

        Write-BRLog "$BRUser created."
    } catch {
        Write-BRLog "Could not create $BRUser : $($_.Exception.Message)"
        throw
    }
} else {
    Write-BRLog "$BRUser exists. Refusing to promote an existing non-administrator."
}

$existingUser = Get-LocalUser -Name $BRUser -ErrorAction SilentlyContinue
if (-not $existingUser) {
    Write-BRLog "The $BRUser account is unavailable. Refusing to enable remote support access."
    Write-Host "The support account could not be verified. RDP and SSH were not enabled."
    exit 1
}
if (-not $existingUser.Enabled) {
    throw 'Existing support account is disabled. Review before proceeding.'
}
$group = (Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction Stop).Name
if (!(Get-LocalGroupMember -Group $group -ErrorAction Stop | Where-Object { $_.SID.Value -eq $existingUser.SID.Value })) {
    if ($wasPresent) { throw 'Existing account requires independent membership review' }
    if (!$PSCmdlet.ShouldProcess($existingUser.SID.Value,'Grant local administrator membership')) { throw 'Membership declined' }
    Add-LocalGroupMember -Group $group -Member $existingUser -ErrorAction Stop
}
}
if ($EnableRdp -and $PSCmdlet.ShouldProcess('Remote Desktop','Configure NLA and scoped access')) {
    Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' UserAuthentication 1 -ErrorAction Stop
    Set-ManagementRule -Name 'BlueRidge-Allow-RDP-3389' -Port 3389
    Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' fDenyTSConnections 0 -ErrorAction Stop
    Start-Service TermService -ErrorAction Stop
}
if ($InstallOpenSSH -and $PSCmdlet.ShouldProcess('OpenSSH Server','Install and scope access')) {
    $cap = Get-WindowsCapability -Online -ErrorAction Stop | Where-Object Name -like 'OpenSSH.Server*' | Select-Object -First 1
    if (!$cap) { throw 'OpenSSH Server unavailable' }
    if ($cap.State -ne 'Installed') {
        $result = Add-WindowsCapability -Online -Name $cap.Name -ErrorAction Stop
        if (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue) {
            Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -RemoteAddress $ManagementAddress -Profile Domain,Private -ErrorAction Stop
        }
        if ($result.RestartNeeded) { throw 'Restart required before enabling SSH' }
    }
    Set-ManagementRule -Name 'BlueRidge-Allow-SSH-22' -Port 22
    Set-Service sshd -StartupType Automatic -ErrorAction Stop
    Start-Service sshd -ErrorAction Stop
}

if ($ApplyPowerSettings) {
# Power settings
# ------------------------------------------------------------

Write-BRLog "Setting High Performance power behavior where available."

try {
    powercfg /setactive SCHEME_MIN
    if ($LASTEXITCODE) { throw "powercfg failed ($LASTEXITCODE)" }

    powercfg /change standby-timeout-ac 0
    if ($LASTEXITCODE) { throw "powercfg failed ($LASTEXITCODE)" }
    powercfg /change hibernate-timeout-ac 0
    if ($LASTEXITCODE) { throw "powercfg failed ($LASTEXITCODE)" }
    powercfg /change monitor-timeout-ac 30
    if ($LASTEXITCODE) { throw "powercfg failed ($LASTEXITCODE)" }

    powercfg /setacvalueindex SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMIN 100
    if ($LASTEXITCODE) { throw "powercfg failed ($LASTEXITCODE)" }
    powercfg /setacvalueindex SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMAX 100
    if ($LASTEXITCODE) { throw "powercfg failed ($LASTEXITCODE)" }
    powercfg /setactive SCHEME_CURRENT
    if ($LASTEXITCODE) { throw "powercfg failed ($LASTEXITCODE)" }

    Write-BRLog "Power settings adjusted."
} catch {
    Write-BRLog "Power setting issue: $($_.Exception.Message)"
    throw
}

# ------------------------------------------------------------
}
if ($TuneDefender) {
# Microsoft Defender tuning, not disabling
# ------------------------------------------------------------

Write-BRLog "Tuning Microsoft Defender without disabling protection."

try {
    Set-MpPreference -ScanAvgCPULoadFactor 20
    Set-MpPreference -DisableEmailScanning $false
    Set-MpPreference -SubmitSamplesConsent 1
    Set-MpPreference -MAPSReporting 1

    Write-BRLog "Defender preferences adjusted."
} catch {
    Write-BRLog "Defender tuning issue: $($_.Exception.Message)"
}

# ------------------------------------------------------------
}
# Write recurring maintenance script
# ------------------------------------------------------------

Write-BRLog "Writing maintenance script: $MaintScript"

$MaintenanceContent = @'
#requires -RunAsAdministrator
#requires -Version 5.1
$ErrorActionPreference = 'Stop'

$BRRoot = "C:\ProgramData\BlueRidge"
$LogDir = "$BRRoot\Logs"
$LogFile = "$LogDir\maintenance.log"

New-Item -ItemType Directory -Force -Path $BRRoot, $LogDir | Out-Null

function Write-BRLog {
    param([string]$Message)

    $stamp = Get-Date -Format "yyyy-MM-dd hh:mm:ss tt"
    $line = "[$stamp] $Message"

    Write-Host $line
    Add-Content -Path $LogFile -Value $line
}

function Clear-FolderContents {
    param([string]$Path)

    if (Test-Path $Path) {
        Write-BRLog "Cleaning: $Path"

        try {
            Get-ChildItem -LiteralPath $Path -File -Force -ErrorAction Stop |
                Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) -and !($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
                Remove-Item -Force -ErrorAction Stop
        } catch {
            $script:issues++
            Write-BRLog "Could not fully clean $Path : $($_.Exception.Message)"
        }
    }
}

function Clear-ChromiumCachesForBrowser {
    param(
        [string]$BrowserName,
        [string]$UserDataRoot
    )

    if (-not (Test-Path $UserDataRoot)) {
        return
    }

    Write-BRLog "Cleaning cache for $BrowserName under $UserDataRoot"

    $ProfileDirs = Get-ChildItem -Path $UserDataRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -eq "Default" -or
            $_.Name -like "Profile *" -or
            $_.Name -eq "Guest Profile"
        }

    foreach ($ProfileDir in $ProfileDirs) {
        $ProfilePath = $ProfileDir.FullName

        $CachePaths = @(
            "$ProfilePath\Cache",
            "$ProfilePath\Code Cache",
            "$ProfilePath\GPUCache",
            "$ProfilePath\Service Worker\CacheStorage",
            "$ProfilePath\Service Worker\ScriptCache",
            "$ProfilePath\Media Cache",
            "$ProfilePath\ShaderCache",
            "$ProfilePath\GrShaderCache",
            "$ProfilePath\DawnCache"
        )

        foreach ($Path in $CachePaths) {
            Clear-FolderContents -Path $Path
        }
    }

    Clear-FolderContents -Path "$UserDataRoot\Crashpad\reports"
    Clear-FolderContents -Path "$UserDataRoot\ShaderCache"
    Clear-FolderContents -Path "$UserDataRoot\GrShaderCache"
}

function Clear-BrowserCaches {
    Write-BRLog "Cleaning Edge and Chrome cache areas while preserving user browser data."

    $UserProfiles = Get-ChildItem "C:\Users" -Directory -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -notin @("Public", "Default", "Default User", "All Users") -and
            $_.FullName -notlike "*Windows*"
        }

    foreach ($Profile in $UserProfiles) {
        $UserRoot = $Profile.FullName

        Clear-ChromiumCachesForBrowser `
            -BrowserName "Microsoft Edge" `
            -UserDataRoot "$UserRoot\AppData\Local\Microsoft\Edge\User Data"

        Clear-ChromiumCachesForBrowser `
            -BrowserName "Google Chrome" `
            -UserDataRoot "$UserRoot\AppData\Local\Google\Chrome\User Data"


    }
}

Write-BRLog "=== Blue Ridge maintenance started ==="
$issues = 0

Write-BRLog "Cleaning Windows temp folders."
Clear-FolderContents -Path "C:\Windows\Temp"
Clear-FolderContents -Path "$env:TEMP"

if (Get-Process msedge,chrome -ErrorAction SilentlyContinue) {
    Write-BRLog 'Browser in use. Skipping browser caches.'
} else {
    Clear-BrowserCaches
}

Write-BRLog "Running DISM component cleanup."
try {
    DISM /Online /Cleanup-Image /StartComponentCleanup
    if ($LASTEXITCODE) { throw "DISM exit $LASTEXITCODE" }
} catch {
    $issues++
    Write-BRLog "DISM component cleanup issue: $($_.Exception.Message)"
}

Write-BRLog "Updating Microsoft Defender signatures."
try {
    Update-MpSignature
} catch {
    $issues++
    Write-BRLog "Defender signature update issue: $($_.Exception.Message)"
}

Write-BRLog "Running Microsoft Defender quick scan."
try {
    Start-MpScan -ScanType QuickScan
} catch {
    $issues++
    Write-BRLog "Defender quick scan issue: $($_.Exception.Message)"
}

Write-BRLog "Running media-appropriate optimization on C:."
try {
    Optimize-Volume C -Verbose
} catch {
    $issues++
    Write-BRLog "Optimize-Volume issue: $($_.Exception.Message)"
}

if ($issues) { Write-BRLog "Maintenance warnings: $issues"; exit 2 }
Write-BRLog "=== Blue Ridge maintenance completed ==="
'@

[void][scriptblock]::Create($MaintenanceContent)
$previous = @(Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object TaskName -eq $TaskName)
$archive = Join-Path $BRRoot ("Before-" + [guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $archive -ErrorAction Stop | Out-Null
if ($previous.Count) {
    $xml = Export-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction Stop
    if (!$xml) { throw 'Task export failed' }
    $xml | Set-Content (Join-Path $archive 'task.xml') -Encoding Unicode -ErrorAction Stop
}
if (Test-Path -LiteralPath $MaintScript) { Copy-Item -LiteralPath $MaintScript -Destination $archive -ErrorAction Stop }
Write-BRLog "Previous task and runner, if present: $archive"
Set-Content -Path $MaintScript -Value $MaintenanceContent -Encoding UTF8 -ErrorAction Stop

# ------------------------------------------------------------
# Run initial cleanup pass now
# ------------------------------------------------------------

Write-BRLog "Running initial maintenance pass now."

try {
    PowerShell.exe -NoProfile -ExecutionPolicy Bypass -File $MaintScript
    if ($LASTEXITCODE -eq 2) { Write-Warning "Initial cleanup incomplete. Review maintenance.log" }
    elseif ($LASTEXITCODE -ne 0) { throw "Review command exit code $LASTEXITCODE" }
} catch {
    Write-BRLog "Initial maintenance pass issue: $($_.Exception.Message)"
    throw
}

# ------------------------------------------------------------
# Initial deep Windows repair
# ------------------------------------------------------------

Write-BRLog "Running DISM RestoreHealth."

try {
    DISM /Online /Cleanup-Image /RestoreHealth
    if ($LASTEXITCODE -ne 0) { throw "Review command exit code $LASTEXITCODE" }
} catch {
    Write-BRLog "DISM RestoreHealth issue: $($_.Exception.Message)"
    throw
}

Write-BRLog "Running SFC scan."

try {
    sfc /scannow
    if ($LASTEXITCODE -ne 0) { throw "Review command exit code $LASTEXITCODE" }
} catch {
    Write-BRLog "SFC issue: $($_.Exception.Message)"
    throw
}

Write-BRLog "Running media-appropriate optimization on C:."

try {
    Optimize-Volume C -Verbose
} catch {
    Write-BRLog "Volume optimization issue: $($_.Exception.Message)"
}

# ------------------------------------------------------------
# Open Windows Update and Microsoft Store update pages for manual review
# ------------------------------------------------------------

Write-BRLog "Opening Windows Update settings for manual review."

try {
    Start-Process "ms-settings:windowsupdate"
} catch {
    Write-BRLog "Could not open Windows Update settings: $($_.Exception.Message)"
}

Write-BRLog "Opening Microsoft Store updates page for manual review."

try {
    Start-Process "ms-windows-store://downloadsandupdates"
} catch {
    Write-BRLog "Could not open Microsoft Store updates page: $($_.Exception.Message)"
}

# ------------------------------------------------------------
# Scheduled task: Tuesday and Friday at 2 AM
# Create only if it does not already exist
# ------------------------------------------------------------

Write-BRLog "Checking scheduled task: $TaskName"

try {
    $ExistingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue

    if ($ExistingTask) {
        Write-BRLog "Scheduled task already exists. Leaving existing task as-is."
    } else {
        Write-BRLog "Creating scheduled task: $TaskName"

        $Action = New-ScheduledTaskAction `
            -Execute "PowerShell.exe" `
            -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$MaintScript`""

        $Trigger1 = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Tuesday -At 2:00AM
        $Trigger2 = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Friday -At 2:00AM

        $Principal = New-ScheduledTaskPrincipal `
            -UserId "SYSTEM" `
            -LogonType ServiceAccount `
            -RunLevel Highest

        $Settings = New-ScheduledTaskSettingsSet `
            -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries `
            -StartWhenAvailable `
            -MultipleInstances IgnoreNew `
            -ExecutionTimeLimit (New-TimeSpan -Hours 4)

        Register-ScheduledTask `
            -TaskName $TaskName `
            -Action $Action `
            -Trigger @($Trigger1, $Trigger2) `
            -Principal $Principal `
            -Settings $Settings | Out-Null

        Write-BRLog "Scheduled task created for Tuesday and Friday at 2:00 AM."
    }
} catch {
    Write-BRLog "Scheduled task issue: $($_.Exception.Message)"
    throw
}

# ------------------------------------------------------------
# Final status
# ------------------------------------------------------------

Write-BRLog "Checking final service status."

$sshdStatus = Get-Service sshd -ErrorAction SilentlyContinue
$rdpStatus  = Get-Service TermService -ErrorAction SilentlyContinue

if ($sshdStatus) {
    Write-BRLog "sshd status: $($sshdStatus.Status)"
} else {
    Write-BRLog "sshd service not found."
}

if ($rdpStatus) {
    Write-BRLog "Remote Desktop service status: $($rdpStatus.Status)"
} else {
    Write-BRLog "Remote Desktop service not found."
}

Write-BRLog "=== Blue Ridge Windows 11 Standard Maintenance Baseline completed ==="

Write-Host ""
Write-Host "============================================================"
Write-Host "Blue Ridge Standard Maintenance Baseline complete."
Write-Host ""
Write-Host "Scheduled maintenance:"
Write-Host "    Tuesday at 2:00 AM"
Write-Host "    Friday at 2:00 AM"
Write-Host ""
Write-Host "Recommended next steps:"
Write-Host "    Reboot the PC"
Write-Host "    Run Windows Update manually until fully current"
Write-Host "    Review Microsoft Store updates"
Write-Host "    Test SSH or RDP only when selected"
Write-Host ""
Write-Host "Useful checks:"
Write-Host "    Get-Service sshd,TermService"
Write-Host "    Get-NetFirewallRule -DisplayName '*Blue Ridge*'"
Write-Host "    Get-LocalGroupMember 'Administrators'"
Write-Host "    Get-LocalGroupMember 'Remote Desktop Users'"
Write-Host "    Get-ScheduledTask 'Blue Ridge Twice Weekly Maintenance'"
Write-Host ""
Write-Host "Minimal logs:"
Write-Host "    C:\ProgramData\BlueRidge\Logs\setup.log"
Write-Host "    C:\ProgramData\BlueRidge\Logs\maintenance.log"
Write-Host "============================================================"
