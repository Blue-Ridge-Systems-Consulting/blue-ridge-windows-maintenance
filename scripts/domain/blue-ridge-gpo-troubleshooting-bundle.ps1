<#
.SYNOPSIS
`gpresult`, policy events, DC discovery, secure channel, time, DNS, and optional `gpupdate` bundle
.EXAMPLE
.\scripts\domain\blue-ridge-gpo-troubleshooting-bundle.ps1 -WhatIf
#>

#requires -RunAsAdministrator
#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param([switch]$RunGpUpdate)
if (!$PSCmdlet.ShouldProcess($env:COMPUTERNAME,"Run gpo-troubleshooting-bundle with $($PSBoundParameters.Keys -join ', ')")) { return }
$root = 'C:\ProgramData\BlueRidge\GPOReports'
$logs = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Force -Path $root, $logs | Out-Null
$s = Get-Date -Format yyyyMMdd-HHmmss
$d = Join-Path $root "gpo-$env:COMPUTERNAME-$s"
New-Item -ItemType Directory -Force -Path $d | Out-Null
Start-Transcript -Path (Join-Path $logs 'gpo-troubleshooting-bundle.log') -Append | Out-Null
try {
    $computer = Get-CimInstance Win32_ComputerSystem
    $computer | Select-Object Name, Domain, PartOfDomain, DomainRole | Export-Csv (Join-Path $d domain-state.csv) -NoTypeInformation
    gpresult /r /scope computer | Out-File (Join-Path $d gpresult-computer.txt)
    if ($LASTEXITCODE) {
        Write-Warning "gpresult-computer.txt failed ($LASTEXITCODE)"
    }
    gpresult /r /scope user | Out-File (Join-Path $d gpresult-user.txt)
    if ($LASTEXITCODE) {
        Write-Warning "gpresult-user.txt failed ($LASTEXITCODE)"
    }
    gpresult /h (Join-Path $d gpresult.html) /f | Out-Null
    if ($computer.PartOfDomain) {
        nltest /dsgetdc:$($computer.Domain) | Out-File (Join-Path $d dc-discovery.txt)
        nltest /sc_query:$($computer.Domain) | Out-File (Join-Path $d secure-channel.txt)
    }
    else {
        'Computer is not domain joined.' | Set-Content (Join-Path $d dc-discovery.txt)
        'Computer is not domain joined.' | Set-Content (Join-Path $d secure-channel.txt)
    }
    w32tm /query /status | Out-File (Join-Path $d time-status.txt)
    ipconfig /all | Out-File (Join-Path $d ipconfig-all.txt)
    $events = Get-WinEvent -FilterHashtable @{
        LogName   = 'Microsoft-Windows-GroupPolicy/Operational'
        StartTime = (Get-Date).AddDays(-7)
    } -ErrorAction SilentlyContinue | Select-Object -First 500 TimeCreated, Id, LevelDisplayName, Level, Message
    $events | Where-Object {
        $_.Level -in 1, 2
    } | Export-Csv (Join-Path $d policy-errors.csv) -NoTypeInformation
    $events | Export-Csv (Join-Path $d group-policy-events.csv) -NoTypeInformation
    if ($RunGpUpdate) {
        gpupdate /force | Out-File (Join-Path $d gpupdate.txt)
        if ($LASTEXITCODE) {
            Write-Warning "gpupdate.txt failed ($LASTEXITCODE)"
        }
    }
    Write-Host "GPO troubleshooting bundle: $d" -ForegroundColor Green
}
finally {
    Stop-Transcript | Out-Null
}
