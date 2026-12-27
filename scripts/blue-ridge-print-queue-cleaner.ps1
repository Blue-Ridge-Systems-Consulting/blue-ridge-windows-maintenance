<#
.SYNOPSIS
Safe print queue and spool-folder cleanup
.EXAMPLE
.\scripts\blue-ridge-print-queue-cleaner.ps1 -WhatIf
.DESCRIPTION
Blue Ridge Print Queue Cleaner

Purpose:
- Clear stuck print jobs
- Clear spooler-side print queue files
- Restart Print Spooler cleanly
- Show printer and queue status before and after
- Avoid removing printers, drivers, ports, or vendor utilities

Use case:
- Run before power-cycling the printer
- Run when jobs are stuck, errored, paused, or not leaving the queue

Does not:
- Delete printers
- Delete printer drivers
- Delete printer ports
- Reset TCP/IP printer ports
- Remove vendor printer utilities
- Change default printer
#>

#requires -RunAsAdministrator
#requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param()
if (!$PSCmdlet.ShouldProcess($env:COMPUTERNAME,'Run interactive queue-cleaner workflow')) { return }
$ErrorActionPreference = "Continue"

$BRRoot = "C:\ProgramData\BlueRidge"
$LogDir = "$BRRoot\Logs"
$LogFile = "$LogDir\print-queue-cleaner.log"

New-Item -ItemType Directory -Force -Path $BRRoot, $LogDir | Out-Null

function Write-BRLog {
    param([string]$Message)

    $stamp = Get-Date -Format "yyyy-MM-dd hh:mm:ss tt"
    $line = "[$stamp] $Message"

    Write-Host $line
    Add-Content -Path $LogFile -Value $line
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

function Show-PrinterStatus {
    param([string]$Label)

    Write-Host ""
    Write-Host "============================================================"
    Write-Host "$Label"
    Write-Host "============================================================"

    try {
        $printers = Get-Printer -ErrorAction SilentlyContinue |
            Select-Object Name, PrinterStatus, JobCount, Type, DriverName, PortName, Shared, Published

        if ($printers) {
            $printers | Format-Table -AutoSize
        } else {
            Write-Host "No printers found by Get-Printer."
        }
    } catch {
        Write-BRLog "Could not show printer status: $($_.Exception.Message)"
    }
}

function Show-PrintJobs {
    param([string]$Label)

    Write-Host ""
    Write-Host "============================================================"
    Write-Host "$Label"
    Write-Host "============================================================"

    try {
        $printers = Get-Printer -ErrorAction SilentlyContinue

        foreach ($printer in $printers) {
            $jobs = Get-PrintJob -PrinterName $printer.Name -ErrorAction SilentlyContinue

            if ($jobs) {
                Write-Host ""
                Write-Host "Printer: $($printer.Name)"
                $jobs |
                    Select-Object PrinterName, ID, DocumentName, UserName, JobStatus, SubmittedTime, Size |
                    Format-Table -AutoSize
            }
        }
    } catch {
        Write-BRLog "Could not show print jobs: $($_.Exception.Message)"
    }
}

function Invoke-SpoolCleanup {
    param($spooler)
    try {
        Stop-Service Spooler -ErrorAction Stop
        $spooler.WaitForStatus('Stopped',[timespan]::FromSeconds(15))
        Clear-SpoolFolder
    } finally {
        Start-Service Spooler -ErrorAction Stop
        $spooler.WaitForStatus('Running',[timespan]::FromSeconds(15))
    }
}

function Clear-SpoolFolder {
    $spoolPath = "$env:SystemRoot\System32\spool\PRINTERS"

    Write-BRLog "Clearing spool folder: $spoolPath"

    if (-not (Test-Path $spoolPath)) {
        throw "Spool folder not found: $spoolPath"
    }

    Get-ChildItem -LiteralPath $spoolPath -File -Force -ErrorAction Stop |
        Remove-Item -Force -ErrorAction Stop
    if (Get-ChildItem -LiteralPath $spoolPath -File -Force -ErrorAction Stop) { throw 'Queue files remain' }
    Write-BRLog "Spool folder cleared."
}

function Resume-PausedPrinters {
    Write-BRLog "Checking for paused printers."

    try {
        $printers = Get-Printer -ErrorAction SilentlyContinue

        foreach ($printer in $printers) {
            try {
                if ($printer.PrinterStatus -eq "Paused") {
                    Write-BRLog "Printer appears paused. Attempting to resume: $($printer.Name)"
                    Resume-Printer -Name $printer.Name -ErrorAction SilentlyContinue
                }
            } catch {
                Write-BRLog "Could not resume printer $($printer.Name): $($_.Exception.Message)"
            }
        }
    } catch {
        Write-BRLog "Paused printer check issue: $($_.Exception.Message)"
    }
}

function Clear-PrinterErrorStates {
    Write-BRLog "Checking printer queues for obvious error/paused/offline states."

    try {
        $printers = Get-Printer -ErrorAction SilentlyContinue

        foreach ($printer in $printers) {
            Write-BRLog "Printer found: $($printer.Name) | Status: $($printer.PrinterStatus) | Jobs: $($printer.JobCount)"
        }
    } catch {
        Write-BRLog "Printer status check issue: $($_.Exception.Message)"
    }
}

Write-BRLog "=== Blue Ridge Print Queue Cleaner started ==="

Show-PrinterStatus -Label "Printer status before cleanup"
Show-PrintJobs -Label "Print jobs before cleanup"

$spooler = Get-Service Spooler -ErrorAction Stop
if ($spooler.Status -ne 'Running') { throw 'Spooler was not running. Review service state first.' }
if ((Read-Host 'Type CLEAR to permanently discard all queued print jobs') -cne 'CLEAR') { return }
Invoke-SpoolCleanup $spooler

Resume-PausedPrinters
Clear-PrinterErrorStates

Show-PrinterStatus -Label "Printer status after cleanup"
Show-PrintJobs -Label "Print jobs after cleanup"

Write-BRLog "=== Blue Ridge Print Queue Cleaner completed ==="

Write-Host ""
Write-Host "============================================================"
Write-Host "Blue Ridge Print Queue Cleaner completed."
Write-Host ""
Write-Host "What it did:"
Write-Host "    Cleared print jobs"
Write-Host "    Restarted Print Spooler"
Write-Host "    Cleared spool folder"
Write-Host "    Checked printer status"
Write-Host ""
Write-Host "What it did NOT do:"
Write-Host "    Did not delete printers"
Write-Host "    Did not delete drivers"
Write-Host "    Did not delete ports"
Write-Host "    Did not change default printer"
Write-Host ""
Write-Host "Log:"
Write-Host "    $LogFile"
Write-Host "============================================================"
