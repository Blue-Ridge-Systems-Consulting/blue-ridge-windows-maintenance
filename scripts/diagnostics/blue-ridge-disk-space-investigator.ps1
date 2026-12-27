<#
.SYNOPSIS
Volume status, largest files, and optional user-profile size analysis
.EXAMPLE
.\scripts\diagnostics\blue-ridge-disk-space-investigator.ps1
#>

#requires -Version 5.1
[CmdletBinding()]
param([string]$Path = 'C:\', [ValidateRange(1, 1000)][int]$Top = 50, [switch]$IncludeUserProfiles)
$root = 'C:\ProgramData\BlueRidge\DiskReports'
$logs = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Force -Path $root, $logs | Out-Null
$s = Get-Date -Format yyyyMMdd-HHmmss
$d = Join-Path $root "disk-$env:COMPUTERNAME-$s"
New-Item -ItemType Directory -Force -Path $d | Out-Null
Start-Transcript -Path (Join-Path $logs 'disk-space-investigator.log') -Append | Out-Null
try {
    Get-Volume | Where-Object DriveLetter | Select-Object DriveLetter, FileSystemLabel, FileSystem, HealthStatus, @{
        n = 'SizeGB'
        e = {
            [math]::Round($_.Size / 1GB, 2)
        }
    }, @{
        n = 'FreeGB'
        e = {
            [math]::Round($_.SizeRemaining / 1GB, 2)
        }
    }, @{
        n = 'FreePercent'
        e = {
            if ($_.Size) {
                [math]::Round(($_.SizeRemaining / $_.Size) * 100, 1)
            }
        }
    } | Export-Csv (Join-Path $d volumes.csv) -NoTypeInformation
    $largest = [Collections.Generic.List[object]]::new()
    $scanErrors = @()
    Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable +scanErrors | ForEach-Object {
        if ($largest.Count -lt $Top -or $_.Length -gt $largest[$largest.Count - 1].Length) {
            $lo = 0
            $hi = $largest.Count
            while ($lo -lt $hi) {
                $mid = ($lo + $hi) -shr 1
                if ($largest[$mid].Length -gt $_.Length) {
                    $lo = $mid + 1
                }
                else {
                    $hi = $mid
                }
            }
            $largest.Insert($lo, $_)
            if ($largest.Count -gt $Top) {
                $largest.RemoveAt($Top)
            }
        }
    }
    $files = $largest | Select-Object FullName, @{
        n = 'SizeGB'
        e = {
            [math]::Round($_.Length / 1GB, 3)
        }
    }, LastWriteTime
    $files | Export-Csv (Join-Path $d largest-files.csv) -NoTypeInformation
    if ($IncludeUserProfiles) {
        Get-ChildItem C:\Users -Directory -Force -ErrorAction SilentlyContinue -ErrorVariable +scanErrors | ForEach-Object {
            $sum = (Get-ChildItem $_.FullName -File -Recurse -Force -ErrorAction SilentlyContinue -ErrorVariable +scanErrors | Measure-Object Length -Sum).Sum
            [pscustomobject]@{
                Profile = $_.FullName
                SizeGB  = [math]::Round($sum / 1GB, 2)
            }
        } | Sort-Object SizeGB -Descending | Export-Csv (Join-Path $d profile-sizes.csv) -NoTypeInformation
    }
    if ($scanErrors.Count) {
        Write-Warning "Incomplete scan. $($scanErrors.Count) enumeration errors"
    }
    @{
        EnumerationErrors = $scanErrors.Count
        Path              = $Path
    } | ConvertTo-Json | Set-Content (Join-Path $d coverage.json)
    Write-Host "Disk report: $d" -ForegroundColor Green
    Write-Verbose 'This script reports only; it does not delete files.'
}
finally {
    Stop-Transcript | Out-Null
}
