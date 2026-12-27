<#
.SYNOPSIS
Windows licensing state, channel, partial key, grace state, and expiration output
.EXAMPLE
.\scripts\diagnostics\blue-ridge-windows-activation-check.ps1
#>

#requires -Version 5.1
[CmdletBinding()]
param()
$root = 'C:\ProgramData\BlueRidge\ActivationReports'
$logs = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Force -Path $root, $logs | Out-Null
$s = Get-Date -Format yyyyMMdd-HHmmss
$d = Join-Path $root "activation-$env:COMPUTERNAME-$s"
New-Item -ItemType Directory -Force -Path $d | Out-Null
Start-Transcript -Path (Join-Path $logs 'windows-activation-check.log') -Append | Out-Null
try {
    $products = Get-CimInstance SoftwareLicensingProduct -ErrorAction SilentlyContinue | Where-Object {
        $_.PartialProductKey -and $_.Name -match 'Windows'
    } | Select-Object Name, Description, LicenseStatus, GracePeriodRemaining, ProductKeyChannel
    if (!$products) {
        Write-Warning 'Activation status unavailable'
    }
    $products | Export-Csv (Join-Path $d activation-products.csv) -NoTypeInformation
    cscript.exe //Nologo "$env:SystemRoot\System32\slmgr.vbs" /xpr | Out-File (Join-Path $d expiration.txt)
    if ($LASTEXITCODE) {
        Write-Warning "Expiration query failed ($LASTEXITCODE)"
    }
    cscript.exe //Nologo "$env:SystemRoot\System32\slmgr.vbs" /dlv | Out-File (Join-Path $d detailed-license.txt)
    if ($LASTEXITCODE) {
        Write-Warning "License query failed ($LASTEXITCODE)"
    }
    $map = @{
        0 = 'Unlicensed'
        1 = 'Licensed'
        2 = 'OOB Grace'
        3 = 'OOT Grace'
        4 = 'Non-Genuine Grace'
        5 = 'Notification'
        6 = 'Extended Grace'
    }
    $products | ForEach-Object {
        Write-Host ("{0}: {1}" -f $_.Name, $map[[int]$_.LicenseStatus])
    }
    Write-Host "Activation report: $d" -ForegroundColor Green
}
finally {
    Stop-Transcript | Out-Null
}
