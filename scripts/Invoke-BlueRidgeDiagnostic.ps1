<#
.SYNOPSIS
Runs one standalone diagnostic and produces an execution summary.
.EXAMPLE
.\Invoke-BlueRidgeDiagnostic.ps1 -Name windows-health-report -Json
.DESCRIPTION
Only scripts in diagnostics are eligible. Existing report destinations remain
unchanged. LogPath adds a JSON summary without collecting raw diagnostic output.
#>

#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]+$')][string]$Name,
    [string]$LogPath,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$tool = Join-Path $PSScriptRoot "diagnostics/blue-ridge-$Name.ps1"
if (!(Test-Path -LiteralPath $tool -PathType Leaf)) { throw 'Unknown diagnostic' }
if (!$PSCmdlet.ShouldProcess($Name,'Run diagnostic and write reports')) { return }
$start = Get-Date
$warnings = 0
$failures = 0
try {
    & $tool 2>&1 3>&1 6>&1 | ForEach-Object {
        if ($_ -is [Management.Automation.WarningRecord]) { $warnings++ }
        if ($_ -is [Management.Automation.ErrorRecord]) { $failures++ }
        if (!$Json) { $_ | Out-Host }
    }
} catch {
    $failures++
    if (!$Json) { Write-Warning $_.Exception.Message }
}
$result = [pscustomobject]@{
    Computer = $env:COMPUTERNAME
    Diagnostic = $Name
    Started = $start.ToString('o')
    DurationSeconds = [math]::Round(((Get-Date) - $start).TotalSeconds, 2)
    Errors = $failures
    Warnings = $warnings
    Execution = if ($failures) { 'Failed' } elseif ($warnings) { 'CompletedWithWarnings' } else { 'Completed' }
}
if ($LogPath) { $result | ConvertTo-Json | Out-File -LiteralPath $LogPath -Encoding UTF8 -NoClobber }
if ($Json) { $result | ConvertTo-Json } else { $result }
if ($failures) { exit 1 }
if ($warnings) { exit 2 }
exit 0
