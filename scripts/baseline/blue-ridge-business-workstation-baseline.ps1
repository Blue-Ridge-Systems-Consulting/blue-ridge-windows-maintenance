<#
.SYNOPSIS
Conservative SMB workstation baseline with before-state capture and optional RDP/OpenSSH/power setup
.EXAMPLE
.\scripts\baseline\blue-ridge-business-workstation-baseline.ps1 -WhatIf
#>

#requires -RunAsAdministrator
#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param([string[]]$ManagementAddress, [switch]$EnableRdp, [switch]$InstallOpenSSH, [switch]$CreateRestorePoint, [switch]$ApplyPowerSettings)
if ($WhatIfPreference) {
    Write-Host "Preview only. No changes or files will be made for $($MyInvocation.MyCommand.Name). Selected options: $($PSBoundParameters.Keys -join ', ')"
    return
}
if ($EnableRdp -or $InstallOpenSSH) {
    if (!$ManagementAddress) {
        throw 'Supply explicit management IP addresses or CIDR ranges'
    }
    foreach ($entry in $ManagementAddress) {
        $parts = $entry.Split('/')
        $ip = [ipaddress]::None
        if ($parts.Count -gt 2 -or ![ipaddress]::TryParse($parts[0], [ref]$ip) -or
            ($parts.Count -eq 2 -and ($parts[1] -notmatch '^[1-9][0-9]{0,2}$' -or [int]$parts[1] -gt 8 * $ip.GetAddressBytes().Length))) {
            throw 'Invalid management IP address or prefix'
        }
    }
}
function Set-ManagementRule {
    param([string]$Name, [int]$Port)
    $rule = Get-NetFirewallRule -Name $Name -ErrorAction SilentlyContinue
    $scope = @{
        Direction     = 'Inbound'
        Action        = 'Allow'
        Protocol      = 'TCP'
        LocalPort     = $Port
        Profile       = @('Domain', 'Private')
        RemoteAddress = $ManagementAddress
        Enabled       = 'True'
        ErrorAction   = 'Stop'
    }
    if ($rule) {
        Set-NetFirewallRule -Name $Name @scope
    }
    else {
        New-NetFirewallRule -Name $Name -DisplayName $Name @scope | Out-Null
    }
    Write-Warning 'Review other effective firewall rules separately. Independent allow rules are cumulative.'
}
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = 'C:\ProgramData\BlueRidge\Baseline'
$logs = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Force -Path $root, $logs | Out-Null
$s = Get-Date -Format yyyyMMdd-HHmmss
$backup = Join-Path $root "before-$s"
New-Item -ItemType Directory -Force -Path $backup | Out-Null
Start-Transcript -Path (Join-Path $logs 'business-workstation-baseline.log') -Append | Out-Null
function Ok($m) {
    Write-Host "[+] $m" -ForegroundColor Green
}
function Info($m) {
    Write-Host "[*] $m" -ForegroundColor Cyan
}
try {
    $os = Get-CimInstance Win32_OperatingSystem
    if (-not $os -or $os.ProductType -ne 1) {
        throw 'This baseline supports Windows workstations only.'
    }
    Get-ComputerInfo | Select-Object WindowsProductName, WindowsVersion, OsBuildNumber, CsName, CsDomain | ConvertTo-Json | Set-Content (Join-Path $backup computer.json)
    Get-NetFirewallProfile | Export-Csv (Join-Path $backup firewall.csv) -NoTypeInformation
    Get-Service wuauserv, bits, WinDefend, TermService, sshd -ErrorAction SilentlyContinue | Export-Csv (Join-Path $backup services.csv) -NoTypeInformation
    powercfg /getactivescheme | Out-File (Join-Path $backup power-plan.txt)
    if ($LASTEXITCODE -ne 0) {
        throw "powercfg failed ($LASTEXITCODE)"
    }
    if ($CreateRestorePoint -and $PSCmdlet.ShouldProcess($env:SystemDrive, 'Create a system restore point')) {
        try {
            Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction SilentlyContinue
            Checkpoint-Computer -Description 'Before Blue Ridge Business Baseline' -RestorePointType MODIFY_SETTINGS
            Ok 'Restore point created'
        }
        catch {
            Write-Warning $_
        }
    }
    if ($PSCmdlet.ShouldProcess('Windows Update services', 'Set startup type to Manual')) {
        Set-Service wuauserv -StartupType Manual
        Set-Service bits -StartupType Manual
        Ok 'Windows Update services preserved.'
    }
    if ((Get-Command Set-MpPreference -ErrorAction SilentlyContinue) -and $PSCmdlet.ShouldProcess('Microsoft Defender', 'Set scan CPU cap to 20%')) {
        Set-MpPreference -ScanAvgCPULoadFactor 20
        Ok 'Defender scan CPU cap set to 20%.'
    }
    if ($PSCmdlet.ShouldProcess('Windows CloudContent policy', 'Disable consumer features')) {
        New-Item 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' -Force | Out-Null
        New-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' DisableWindowsConsumerFeatures -PropertyType DWord -Value 1 -Force | Out-Null
    }
    if ($ApplyPowerSettings -and $PSCmdlet.ShouldProcess('AC power plan', 'Set monitor timeout to 20 minutes and disable standby')) {
        powercfg /change monitor-timeout-ac 20
        if ($LASTEXITCODE -ne 0) {
            throw "powercfg failed ($LASTEXITCODE)"
        }
        powercfg /change standby-timeout-ac 0
        if ($LASTEXITCODE -ne 0) {
            throw "powercfg failed ($LASTEXITCODE)"
        }
        Ok 'Business AC power defaults applied.'
    }
    if ($EnableRdp -and $PSCmdlet.ShouldProcess('Remote Desktop', 'Configure NLA and scoped access')) {
        Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' UserAuthentication 1 -ErrorAction Stop
        Set-ManagementRule -Name 'BlueRidge-Allow-RDP-3389' -Port 3389
        Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' fDenyTSConnections 0 -ErrorAction Stop
        Start-Service TermService -ErrorAction Stop
    }
    if ($InstallOpenSSH -and $PSCmdlet.ShouldProcess('OpenSSH Server', 'Install and scope access')) {
        $cap = Get-WindowsCapability -Online -ErrorAction Stop | Where-Object Name -Like 'OpenSSH.Server*' | Select-Object -First 1
        if (!$cap) {
            throw 'OpenSSH Server unavailable'
        }
        if ($cap.State -ne 'Installed') {
            $result = Add-WindowsCapability -Online -Name $cap.Name -ErrorAction Stop
            if (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue) {
                Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -RemoteAddress $ManagementAddress -Profile Domain, Private -ErrorAction Stop
            }
            if ($result.RestartNeeded) {
                throw 'Restart required before enabling SSH'
            }
        }
        Set-ManagementRule -Name 'BlueRidge-Allow-SSH-22' -Port 22
        Set-Service sshd -StartupType Automatic -ErrorAction Stop
        Start-Service sshd -ErrorAction Stop
    }
    Info "Before-state: $backup"
    Write-Warning 'This baseline does not remove applications, disable Defender, disable Windows Update, or create user accounts.'
}
finally {
    Stop-Transcript | Out-Null
}
