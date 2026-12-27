<#
.SYNOPSIS
Recent System/Application warnings and errors grouped into useful patterns
.EXAMPLE
.\scripts\diagnostics\blue-ridge-event-log-triage.ps1
#>

#requires -Version 5.1
[CmdletBinding()]
param([ValidateRange(1, 8760)][int]$Hours = 48, [ValidateRange(1, 50000)][int]$MaxEvents = 500)
$root = 'C:\ProgramData\BlueRidge\EventTriage'
$logs = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Force -Path $root, $logs | Out-Null
$s = Get-Date -Format yyyyMMdd-HHmmss
$d = Join-Path $root "events-$env:COMPUTERNAME-$s"
New-Item -ItemType Directory -Force -Path $d | Out-Null
Start-Transcript -Path (Join-Path $logs 'event-log-triage.log') -Append | Out-Null
try {
    $start = (Get-Date).AddHours(-$Hours)
    $events = foreach ($name in 'System', 'Application') {
        Get-WinEvent -MaxEvents $MaxEvents -FilterHashtable @{
            LogName   = $name
            StartTime = $start
            Level     = 1, 2, 3
        } -ErrorAction SilentlyContinue | Select-Object -First $MaxEvents @{
            n = 'Log'
            e = {
                $name
            }
        }, TimeCreated, Id, LevelDisplayName, ProviderName, Message
    }
    $events | Export-Csv (Join-Path $d events.csv) -NoTypeInformation -Encoding UTF8
    $events | Group-Object Log, ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 40 Count, Name, @{
        n = "Recurring"
        e = {
            $_.Count -gt 1
        }
    }, @{
        n = "MostRecent"
        e = {
            $_.Group[0].TimeCreated
        }
    } | Export-Csv (Join-Path $d top-patterns.csv) -NoTypeInformation
    $events | Group-Object LevelDisplayName | Select-Object Name, Count | Export-Csv (Join-Path $d severity-summary.csv) -NoTypeInformation
    Write-Host "Event triage bundle: $d" -ForegroundColor Green
}
finally {
    Stop-Transcript | Out-Null
}
