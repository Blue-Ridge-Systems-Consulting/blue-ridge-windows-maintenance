<#
.SYNOPSIS
Conservative Windows Update reset with service-state capture and renamed cache folders
.EXAMPLE
.\scripts\repair\blue-ridge-windows-update-reset.ps1 -WhatIf
#>

#requires -RunAsAdministrator
#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$RunDISM,
    [switch]$TriggerScan,
    [switch]$SkipRestorePoint
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$PSCmdlet.ShouldProcess('Windows Update', 'Back up state, stop services, rename caches and recover services')) {
    return
}
$root = 'C:\ProgramData\BlueRidge\WindowsUpdateReset'
$logDir = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Path $root, $logDir -Force | Out-Null
$stamp = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N')
$backupDir = Join-Path $root $stamp
New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
$log = Join-Path $logDir 'windows-update-reset.log'

function Write-Step {
    param([string]$Text) Write-Host "[*] $Text" -ForegroundColor Cyan
}
function Write-Ok {
    param([string]$Text) Write-Host "[+] $Text" -ForegroundColor Green
}
function Write-WarnMsg {
    param([string]$Text) Write-Host "[!] $Text" -ForegroundColor Yellow
}

function Invoke-CacheReset {
    param($Services,$ServiceState,$BackupDir,$Stamp,$WindowsRoot,$Renamed)
    $running = @($serviceState | Where-Object State -EQ Running)
    $recoveryErrors = @()
    try {
        foreach ($svc in $running) {
            Stop-Service -Name $svc.Name -ErrorAction Stop
        }
        foreach ($name in $services) {
            if ((Get-Service -Name $name).Status -ne 'Stopped') {
                throw "Still running: $name"
            }
        }
        foreach ($relative in 'SoftwareDistribution', 'System32\catroot2') {
            $path = Join-Path $WindowsRoot $relative
            if (Test-Path -LiteralPath $path) {
                $dest = "$path.BlueRidge-$stamp"
                Rename-Item -LiteralPath $path -NewName (Split-Path $dest -Leaf) -ErrorAction Stop
                $renamed[$path] = $dest
                $renamed | ConvertTo-Json | Set-Content (Join-Path $backupDir 'renamed.json') -Encoding UTF8
            }
        }
    }
    finally {
        foreach ($svc in $running) {
            try {
                $current = Get-Service -Name $svc.Name -ErrorAction Stop
                if ($current.Status -ne 'Running') {
                    Start-Service -Name $svc.Name -ErrorAction Stop
                    $current.WaitForStatus('Running', [timespan]::FromSeconds(30))
                }
            }
            catch {
                $recoveryErrors += $svc.Name
                Write-Warning $_
            }
        }
        if ($recoveryErrors.Count) {
            throw "Service recovery failed: $recoveryErrors. See $backupDir"
        }
    }

}
$renamed = [ordered]@{}
$services = 'bits', 'wuauserv', 'cryptsvc', 'msiserver'
$serviceState = foreach ($name in $services) {
    $svc = Get-CimInstance Win32_Service -Filter "Name='$name'" -ErrorAction Stop
    if (!$svc -or $svc.State -notin 'Running', 'Stopped') {
        throw "Cannot establish stable state for $name"
    }
    if ($svc) {
        [pscustomobject]@{
            Name      = $name
            State     = $svc.State
            StartMode = $svc.StartMode
        }
    }
}
$serviceState | ConvertTo-Json | Set-Content (Join-Path $backupDir 'service-state.json') -Encoding UTF8

Start-Transcript -Path $log -Append | Out-Null
try {
    if (-not $SkipRestorePoint) {
        Write-Step 'Attempting to create a restore point'
        if ($PSCmdlet.ShouldProcess($env:SystemDrive, 'Create a system restore point')) {
            try {
                Enable-ComputerRestore -Drive "$($env:SystemDrive)\" -ErrorAction SilentlyContinue
                Checkpoint-Computer -Description 'Before Blue Ridge Windows Update Reset' -RestorePointType MODIFY_SETTINGS -ErrorAction Stop | Out-Null
                Write-Ok 'Restore point created'
            }
            catch {
                Write-WarnMsg 'Restore point unavailable or skipped by Windows'
            }
        }
    }

    Invoke-CacheReset -Services $services -ServiceState $serviceState -BackupDir $backupDir -Stamp $stamp -WindowsRoot $env:windir -Renamed $renamed

    if ($RunDISM -and $PSCmdlet.ShouldProcess('Windows component store', 'Run DISM RestoreHealth')) {
        Write-Step 'Running DISM RestoreHealth'
        $p = Start-Process dism.exe -ArgumentList '/Online', '/Cleanup-Image', '/RestoreHealth' -Wait -PassThru -NoNewWindow
        if ($p.ExitCode -eq 3010) {
            Write-Warning 'DISM requires restart'
        }
        elseif ($p.ExitCode -ne 0) {
            throw "DISM failed with $($p.ExitCode)"
        }
    }

    if ($TriggerScan -and $PSCmdlet.ShouldProcess('Windows Update', 'Trigger update scan')) {
        Write-Step 'Triggering Windows Update scan'
        $uso = Join-Path $env:windir 'System32\UsoClient.exe'
        if (Test-Path $uso) {
            Start-Process $uso -ArgumentList 'StartScan' -WindowStyle Hidden
        }
        else {
            Write-WarnMsg 'UsoClient.exe was not found'
        }
    }

    [pscustomobject]@{ SoftwareDistributionBackup =$renamed[(Join-Path $env:windir 'SoftwareDistribution')]
        Catroot2Backup                            = $renamed[(Join-Path $env:windir 'System32\catroot2')]
        CreatedAt                                 = Get-Date
    } | ConvertTo-Json | Set-Content (Join-Path $backupDir 'reset-summary.json') -Encoding UTF8
    Write-Ok "Windows Update reset complete. Backup details: $backupDir"
}
finally {
    Stop-Transcript | Out-Null
}
