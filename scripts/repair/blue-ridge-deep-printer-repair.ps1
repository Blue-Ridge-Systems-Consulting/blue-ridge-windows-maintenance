<#
.SYNOPSIS
Printer/driver/port inventory, queue cleanup, spooler restart, and TCP printer-port testing
.EXAMPLE
.\scripts\repair\blue-ridge-deep-printer-repair.ps1 -WhatIf
#>

#requires -RunAsAdministrator
#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param([string]$PrinterName, [switch]$RestartSpooler, [switch]$ClearQueue, [switch]$TestPorts, [switch]$ExportDrivers)
if (!$PSCmdlet.ShouldProcess($env:COMPUTERNAME,"Run deep-printer-repair with $($PSBoundParameters.Keys -join ', ')")) { return }
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = 'C:\ProgramData\BlueRidge\PrinterRepair'
$logDir = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Force -Path $root, $logDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$log = Join-Path $logDir 'deep-printer-repair.log'
Start-Transcript -Path $log -Append | Out-Null
function Info($m) {
    Write-Host "[*] $m" -ForegroundColor Cyan
}
function Ok($m) {
    Write-Host "[+] $m" -ForegroundColor Green
}
function Warn($m) {
    Write-Host "[!] $m" -ForegroundColor Yellow
}
try {
    Get-CimInstance Win32_Service -Filter "Name='Spooler'" | Select-Object Name,State,StartMode |
        Export-Csv (Join-Path $root "spooler-$stamp.csv") -NoTypeInformation
    $printers = Get-Printer -ErrorAction Stop
    if ($PrinterName) {
        $printers = $printers | Where-Object Name -EQ $PrinterName
        if (-not $printers) {
            throw "Printer not found: $PrinterName"
        }
    }
    $report = $printers | ForEach-Object { $p = $_
        $port = Get-PrinterPort -Name $p.PortName -ErrorAction SilentlyContinue
        [pscustomobject]@{
            Name          = $p.Name
            Driver        = $p.DriverName
            Port          = $p.PortName
            Type          = $p.Type
            Shared        = $p.Shared
            Published     = $p.Published
            PrinterStatus = $p.PrinterStatus
            WorkOffline   = $p.WorkOffline
            PortHost      = if ($port) {
                $port.PrinterHostAddress
            }
            else {
                $null
            }
            Protocol      = if ($port) {
                $port.Protocol
            }
            else {
                $null
            }
        }
    }
    $csv = Join-Path $root "printer-report-$stamp.csv"
    $report | Export-Csv $csv -NoTypeInformation -Encoding UTF8
    Info "Report: $csv"
    if ($ExportDrivers) {
        $driverCsv = Join-Path $root "printer-drivers-$stamp.csv"
        Get-PrinterDriver | Select-Object Name, Manufacturer, MajorVersion, InfPath, DriverPath, ConfigFile, DataFile | Export-Csv $driverCsv -NoTypeInformation -Encoding UTF8
        Ok "Driver inventory: $driverCsv"
    }
    if ($ClearQueue) {
        foreach ($p in $printers) {
            if ($PSCmdlet.ShouldProcess($p.Name, 'Remove visible print jobs')) {
                Get-PrintJob -PrinterName $p.Name -ErrorAction Stop | Remove-PrintJob -ErrorAction Stop
                if (Get-PrintJob -PrinterName $p.Name -ErrorAction Stop) {
                    throw 'Jobs remain in queue'
                }
                Ok "Cleared visible jobs for $($p.Name)"
            }
        }
    }
    if ($RestartSpooler) {
        if ($PSCmdlet.ShouldProcess('Print Spooler', 'Restart service')) {
            if ((Get-Service Spooler).Status -ne 'Running') {
                throw 'Spooler not running'
            }
            Restart-Service Spooler -ErrorAction Stop
            (Get-Service Spooler).WaitForStatus('Running', [timespan]::FromSeconds(30))
            Ok 'Print Spooler restarted'
        }
    }
    if ($TestPorts) {
        foreach ($row in $report | Where-Object PortHost) {
            $hostName = [string]$row.PortHost
            Info "Testing $($row.Name) at $hostName"
            if (Test-Connection $hostName -Count 1 -Quiet -ErrorAction SilentlyContinue) {
                Ok 'ICMP reachable'
            }
            else {
                Warn 'ICMP not reachable'
            }
            foreach ($port in 9100, 515, 631) {
                $t = Test-NetConnection $hostName -Port $port -WarningAction SilentlyContinue
                Write-Host ("  TCP {0}: {1}" -f $port, $t.TcpTestSucceeded)
            }
        }
    }
    Warn 'This helper does not delete printers, ports, or drivers automatically. Use the report to identify stale objects before removal.'
}
finally {
    Stop-Transcript | Out-Null
}
