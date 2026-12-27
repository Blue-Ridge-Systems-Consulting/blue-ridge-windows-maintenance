<#
.SYNOPSIS
SMB shares, sessions, open files, services, configuration, and optional TCP 445 test
.EXAMPLE
.\scripts\diagnostics\blue-ridge-smb-share-diagnostics.ps1
#>

#requires -RunAsAdministrator
#requires -Version 5.1
[CmdletBinding()]
param([string]$Target)
$root = 'C:\ProgramData\BlueRidge\SMBReports'
$logs = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Force -Path $root, $logs | Out-Null
$s = Get-Date -Format yyyyMMdd-HHmmss
$d = Join-Path $root "smb-$env:COMPUTERNAME-$s"
New-Item -ItemType Directory -Force -Path $d | Out-Null
Start-Transcript -Path (Join-Path $logs 'smb-share-diagnostics.log') -Append | Out-Null
try {
    foreach ($role in 'Client', 'Server') {
        $config = if ($role -eq 'Client') {
            Get-SmbClientConfiguration
        }
        else {
            Get-SmbServerConfiguration
        }
        [pscustomobject]@{
            Role            = $role
            SigningRequired = $config.RequireSecuritySignature
            SigningEnabled  = $config.EnableSecuritySignature
        } | Export-Csv (Join-Path $d signing.csv) -Append -NoTypeInformation
    }
    Get-SmbShare | Select-Object Name, Path, Description, CurrentUsers, FolderEnumerationMode, EncryptData, ContinuouslyAvailable | Export-Csv (Join-Path $d shares.csv) -NoTypeInformation
    Get-SmbSession | Select-Object ClientComputerName, ClientUserName, NumOpens, Dialect, Encrypted, Signed | Export-Csv (Join-Path $d sessions.csv) -NoTypeInformation
    Get-SmbOpenFile | Select-Object ClientComputerName, ClientUserName, Path, Permissions, SessionId | Export-Csv (Join-Path $d open-files.csv) -NoTypeInformation
    Get-SmbServerConfiguration | Format-List * | Out-File (Join-Path $d server-config.txt)
    Get-SmbClientConfiguration | Format-List * | Out-File (Join-Path $d client-config.txt)
    Get-Service LanmanServer, LanmanWorkstation | Select-Object Name, Status, StartType | Export-Csv (Join-Path $d services.csv) -NoTypeInformation
    if ($Target) {
        Resolve-DnsName $Target -ErrorAction SilentlyContinue | Out-File (Join-Path $d target-dns.txt)
        Test-NetConnection $Target -Port 445 | Format-List * | Out-File (Join-Path $d target-445.txt)
    }
    Write-Host "SMB diagnostic bundle: $d" -ForegroundColor Green
}
finally {
    Stop-Transcript | Out-Null
}
