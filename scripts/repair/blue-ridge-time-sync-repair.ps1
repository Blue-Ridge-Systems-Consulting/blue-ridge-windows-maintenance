<#
.SYNOPSIS
Capture and repair Windows Time configuration using domain hierarchy or a named peer
.EXAMPLE
.\scripts\repair\blue-ridge-time-sync-repair.ps1 -WhatIf
#>

#requires -RunAsAdministrator
#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param([string]$ManualPeer, [switch]$UseDomainHierarchy, [switch]$Rediscover)
if ($ManualPeer -and $UseDomainHierarchy) {
    throw 'Choose a manual peer or domain hierarchy, not both'
}
$ErrorActionPreference = 'Stop'
if ($WhatIfPreference) {
    Write-Host "Preview only. No changes or files will be made for $($MyInvocation.MyCommand.Name). Selected options: $($PSBoundParameters.Keys -join ', ')"
    return
}
$root = 'C:\ProgramData\BlueRidge\TimeSync'
$logs = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Force -Path $root, $logs | Out-Null
$s = Get-Date -Format yyyyMMdd-HHmmss
$d = Join-Path $root "time-before-$s"
New-Item -ItemType Directory -Force -Path $d | Out-Null
Start-Transcript -Path (Join-Path $logs 'time-sync-repair.log') -Append | Out-Null
try {
    w32tm /query /status | Out-File (Join-Path $d status.txt)
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Before-state unavailable. w32tm failed ($LASTEXITCODE)"
    }
    w32tm /query /configuration | Out-File (Join-Path $d configuration.txt)
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Before-state unavailable. w32tm failed ($LASTEXITCODE)"
    }
    w32tm /query /peers | Out-File (Join-Path $d peers.txt)
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Before-state unavailable. w32tm failed ($LASTEXITCODE)"
    }
    $timeService = Get-Service W32Time -ErrorAction Stop
    $timeService | Select-Object Name,Status,StartType | Export-Csv (Join-Path $d service.csv) -NoTypeInformation
    if ($timeService.Status -ne 'Running') {
        if ($timeService.StartType -eq 'Disabled') { throw 'Windows Time is disabled. Review service policy first.' }
        if (!$PSCmdlet.ShouldProcess('Windows Time service', 'Start without changing startup policy')) { return }
        Start-Service W32Time -ErrorAction Stop
        $timeService.WaitForStatus('Running',[timespan]::FromSeconds(30))
    }
    if ($UseDomainHierarchy -and $PSCmdlet.ShouldProcess('Windows Time', 'Use domain hierarchy')) {
        w32tm /config /syncfromflags:domhier /update | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "w32tm failed ($LASTEXITCODE)"
        }
    }
    if ($ManualPeer -and $PSCmdlet.ShouldProcess('Windows Time', "Use peer $ManualPeer")) {
        w32tm /config /manualpeerlist:"$ManualPeer" /syncfromflags:manual /reliable:no /update | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "w32tm failed ($LASTEXITCODE)"
        }
    }
    if ($PSCmdlet.ShouldProcess('Windows Time', 'Resynchronize')) {
        if ($Rediscover) {
            w32tm /resync /rediscover | Out-File (Join-Path $d resync.txt)
            if ($LASTEXITCODE -ne 0) {
                throw "w32tm failed ($LASTEXITCODE)"
            }
        }
        else {
            w32tm /resync | Out-File (Join-Path $d resync.txt)
            if ($LASTEXITCODE -ne 0) {
                throw "w32tm failed ($LASTEXITCODE)"
            }
        }
    }
    w32tm /query /status
    if ($LASTEXITCODE -ne 0) {
        throw "w32tm failed ($LASTEXITCODE)"
    }
    w32tm /query /source
    if ($LASTEXITCODE -ne 0) {
        throw "w32tm failed ($LASTEXITCODE)"
    }
    Write-Host "Before-state and results: $d" -ForegroundColor Green
}
finally {
    Stop-Transcript | Out-Null
}
