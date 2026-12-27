<#
.SYNOPSIS
Before-state capture plus optional Winsock, TCP/IP, adapter, DHCP, and WinHTTP repair
.EXAMPLE
.\scripts\repair\blue-ridge-deep-network-repair.ps1 -WhatIf
#>

#requires -RunAsAdministrator
#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param([switch]$ResetWinsock, [switch]$ResetTcpIp, [string]$AdapterName, [switch]$ResetAdapters, [switch]$ReleaseRenewDhcp, [switch]$ResetWinHttpProxy, [switch]$RestartComputer, [switch]$NoReboot)
if ($RestartComputer -and $NoReboot) { throw 'Conflicting restart options' }
if ($RestartComputer -or $ResetAdapters -or $ReleaseRenewDhcp -or $ResetTcpIp -or $ResetWinsock -or $ResetWinHttpProxy) {
    if ($env:SSH_CONNECTION -or $env:SESSIONNAME -like 'RDP-*' -or (Get-Variable PSSenderInfo -ValueOnly -ErrorAction SilentlyContinue)) {
        throw 'Use a local console for disruptive network changes'
    }
    if ($ResetAdapters -or $ReleaseRenewDhcp) {
        $target = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Name -eq $AdapterName -and $_.Status -eq 'Up'
            })
        if ($target.Count -ne 1 -or $AdapterName -match '[*?\[\]]') {
            throw 'Specify one active physical -AdapterName without wildcards'
        }
        if ($ReleaseRenewDhcp -and (Get-NetIPInterface -InterfaceIndex $target[0].ifIndex -AddressFamily IPv4 -ErrorAction Stop).Dhcp -ne 'Enabled') {
            throw 'DHCP is not enabled'
        }
    }
}
if ($WhatIfPreference) {
    Write-Host "Preview only. No changes or files will be made for $($MyInvocation.MyCommand.Name). Selected options: $($PSBoundParameters.Keys -join ', ')"
    return
}
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = 'C:\ProgramData\BlueRidge\NetworkRepair'
$logDir = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Force -Path $root, $logDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$bundle = Join-Path $root "network-before-$stamp"
New-Item -ItemType Directory -Force -Path $bundle | Out-Null
Start-Transcript -Path (Join-Path $logDir 'deep-network-repair.log') -Append | Out-Null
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
    Get-NetIPConfiguration | Format-List * | Out-File (Join-Path $bundle 'ipconfig.txt')
    Get-NetRoute | Sort-Object DestinationPrefix, RouteMetric | Export-Csv (Join-Path $bundle 'routes.csv') -NoTypeInformation
    Get-DnsClientServerAddress | Export-Csv (Join-Path $bundle 'dns.csv') -NoTypeInformation
    Get-NetAdapter | Export-Csv (Join-Path $bundle 'adapters.csv') -NoTypeInformation
    netsh winhttp show proxy | Out-File (Join-Path $bundle 'winhttp-proxy.txt')
    if ($LASTEXITCODE -ne 0) {
        throw "netsh failed ($LASTEXITCODE)"
    }
    route print | Out-File (Join-Path $bundle 'route-print.txt')
    if ($LASTEXITCODE -ne 0) {
        throw "route failed ($LASTEXITCODE)"
    }
    ipconfig /all | Out-File (Join-Path $bundle 'ipconfig-all.txt')
    if ($LASTEXITCODE -ne 0) {
        throw "ipconfig failed ($LASTEXITCODE)"
    }
    Ok "Before-state saved: $bundle"
    if ($PSCmdlet.ShouldProcess('DNS, NetBIOS, and ARP caches', 'Clear')) {
        Clear-DnsClientCache
        nbtstat -R | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "nbtstat failed ($LASTEXITCODE)"
        }
        nbtstat -RR | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "nbtstat failed ($LASTEXITCODE)"
        }
        arp -d * 2>$null
        if ($LASTEXITCODE -ne 0) {
            throw "arp failed ($LASTEXITCODE)"
        }
        Ok 'Cleared DNS, NetBIOS, and ARP caches.'
    }
    if ($ResetWinsock -and $PSCmdlet.ShouldProcess('Winsock catalog', 'Reset')) {
        netsh winsock reset | Out-File (Join-Path $bundle 'winsock-reset.txt')
        if ($LASTEXITCODE -ne 0) {
            throw "netsh failed ($LASTEXITCODE)"
        }
        Ok 'Winsock reset requested.'
    }
    if ($ResetTcpIp -and $PSCmdlet.ShouldProcess('TCP/IP stack', 'Reset')) {
        netsh int ip reset (Join-Path $bundle 'tcpip-reset.txt') | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "netsh failed ($LASTEXITCODE)"
        }
        Ok 'TCP/IP reset requested.'
    }
    if ($ResetWinHttpProxy -and $PSCmdlet.ShouldProcess('WinHTTP proxy', 'Reset to direct')) {
        netsh winhttp reset proxy | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "netsh failed ($LASTEXITCODE)"
        }
        Ok 'WinHTTP proxy reset.'
    }
    if ($ReleaseRenewDhcp -and $PSCmdlet.ShouldProcess('DHCP adapters', 'Release and renew')) {
        try {
            ipconfig /release $AdapterName | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "ipconfig failed ($LASTEXITCODE)"
            }
        }
        finally {
            ipconfig /renew $AdapterName | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "ipconfig failed ($LASTEXITCODE)"
            }
        }
        Ok 'DHCP release/renew completed.'
    }
    if ($ResetAdapters -and $PSCmdlet.ShouldProcess($AdapterName, 'Restart physical adapter')) {
        try {
            Disable-NetAdapter -InputObject $target[0] -Confirm:$false
        }
        finally {
            Enable-NetAdapter -InputObject $target[0] -Confirm:$false
        }
        Start-Sleep -Seconds 5
        if ((Get-NetAdapter -Name $AdapterName).Status -ne 'Up') {
            throw 'Adapter has not recovered'
        }
    }
    Warn 'VPN clients, Wi-Fi profiles, certificates, and domain membership were not removed.'
    if ($RestartComputer -and $PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Restart computer')) {
        Restart-Computer -ErrorAction Stop
    }
    else {
        Info 'A restart is recommended when Winsock, TCP/IP, or adapters were reset.'
    }
}
finally {
    Stop-Transcript | Out-Null
}
