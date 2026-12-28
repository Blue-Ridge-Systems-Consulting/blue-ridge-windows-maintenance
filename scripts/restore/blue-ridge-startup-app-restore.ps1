<#
.SYNOPSIS
Restores backed-up Run entries, moved Startup-folder items, and disabled startup tasks
.EXAMPLE
.\scripts\restore\blue-ridge-startup-app-restore.ps1 -WhatIf
#>

#requires -RunAsAdministrator
#requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ToolRoot = 'C:\ProgramData\BlueRidge\StartupAppChecker'
)

if (!$PSCmdlet.ShouldProcess($ToolRoot,'Restore selected startup entries')) { return }
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$disabledFolder = Join-Path $ToolRoot 'DisabledStartupItems'
$reviewCsv = Join-Path $ToolRoot 'startup-review.csv'
$disabledFolderCsv = Join-Path $ToolRoot 'disabled-startup-folder-items.csv'
$disabledTaskCsv = Join-Path $ToolRoot 'disabled-scheduled-tasks.csv'
$logDir = 'C:\ProgramData\BlueRidge\Logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir 'startup-app-restore.log'
Start-Transcript -Path $log -Append | Out-Null

function Write-Info { param([string]$Text) Write-Host "[*] $Text" -ForegroundColor Cyan }
function Write-Ok { param([string]$Text) Write-Host "[+] $Text" -ForegroundColor Green }
function Write-WarnMsg { param([string]$Text) Write-Host "[!] $Text" -ForegroundColor Yellow }

function Restore-RegistryStartup {
    param($item)
    $ErrorActionPreference = 'Stop'
    if (-not (Test-Path $item.OriginalPath)) { New-Item -Path $item.OriginalPath -Force | Out-Null }
    $key = Get-Item -LiteralPath $item.OriginalPath
    if ($item.Kind -notin 'String','ExpandString') { throw 'Unsupported registry type' }
    if ($key.GetValueNames() -contains $item.OriginalName) { throw 'Registry entry already exists' }
    New-ItemProperty -LiteralPath $item.OriginalPath -Name $item.OriginalName -Value $item.OriginalCommand -PropertyType $item.Kind | Out-Null
    if ($key.GetValueKind($item.OriginalName).ToString() -ne $item.Kind -or
        $key.GetValue($item.OriginalName,$null,'DoNotExpandEnvironmentNames') -cne $item.OriginalCommand) {
        throw 'Restored registry entry could not be verified'
    }
    Remove-Item -Path $item.BackupPath -Recurse -Force
}

function Get-RegistryBackups {
    $items = @()
    foreach ($root in @('HKCU:\Software\BlueRidge\DisabledStartup','HKLM:\Software\BlueRidge\DisabledStartup')) {
        if (-not (Test-Path $root)) { continue }
        foreach ($key in Get-ChildItem $root -ErrorAction SilentlyContinue) {
            try {
                $p = Get-ItemProperty $key.PSPath -ErrorAction Stop
                $items += [pscustomobject]@{
                    Type='Registry'; DisplayName=$p.OriginalName; BackupPath=$key.PSPath
                    OriginalPath=$p.OriginalPath; OriginalName=$p.OriginalName; OriginalCommand=$p.OriginalCommand
                    Kind=if ($p.PSObject.Properties['OriginalKind']) { $p.OriginalKind } else { 'String' }
                }
            } catch { Write-WarnMsg "Could not read registry backup $($key.PSPath)" }
        }
    }
    $items
}

function Get-FolderBackups {
    if (-not (Test-Path $disabledFolder)) { return @() }
    $seen = @{}
    if (Test-Path $disabledFolderCsv) {
        foreach ($item in Import-Csv $disabledFolderCsv) {
            if (Test-Path -LiteralPath $item.BackupPath -PathType Leaf) {
                $fullPath = (Get-Item -LiteralPath $item.BackupPath).FullName
                if ($seen.ContainsKey($fullPath)) { continue }
                $seen[$fullPath] = $true
                [pscustomobject]@{
                    Type='Startup Folder'; DisplayName=$item.Name; BackupPath=$item.BackupPath
                    OriginalPath=$item.OriginalPath; OriginalName=$item.Name; OriginalCommand=$null
                }
            }
        }
    }

    # Compatibility fallback for backups created before metadata tracking existed.
    $review = if (Test-Path $reviewCsv) { @(Import-Csv $reviewCsv) } else { @() }
    foreach ($file in Get-ChildItem $disabledFolder -File -ErrorAction SilentlyContinue) {
        if ($seen.ContainsKey($file.FullName)) { continue }
        $originalName = $file.Name -replace '^\d{8}-\d{6}-',''
        $matchesForFile = @($review | Where-Object { $_.Source -eq 'Startup Folder' -and $_.Name -eq $originalName })
        [pscustomobject]@{
            Type='Startup Folder'; DisplayName=$originalName; BackupPath=$file.FullName
            OriginalPath=if($matchesForFile.Count -eq 1){$matchesForFile[0].Path}else{$null}; OriginalName=$originalName; OriginalCommand=$null
        }
    }
}

function Get-TaskBackups {
    if (-not (Test-Path $disabledTaskCsv)) { return @() }
    foreach ($item in Import-Csv $disabledTaskCsv) {
        $task = Get-ScheduledTask -TaskName $item.TaskName -TaskPath $item.TaskPath -ErrorAction SilentlyContinue
        if ($task -and $task.State -eq 'Disabled') {
            $full = if ($item.OriginalPath) { $item.OriginalPath } else { "$($item.TaskPath)$($item.TaskName)" }
            [pscustomobject]@{ Type='Scheduled Task'; DisplayName=$full; BackupPath=$null; OriginalPath=$full; TaskName=$item.TaskName; TaskPath=$item.TaskPath }
        }
    }
}

function Remove-CsvRecord {
    param([string]$Path,[scriptblock]$Keep)
    if (-not (Test-Path $Path)) { return }
    $remaining = @(Import-Csv $Path | Where-Object $Keep)
    if ($remaining.Count -gt 0) { $remaining | Export-Csv $Path -NoTypeInformation -Encoding UTF8 }
    else { Remove-Item $Path -Force }
}

try {
    $items = @(Get-RegistryBackups; Get-FolderBackups; Get-TaskBackups)
    if (-not $items -or $items.Count -eq 0) { throw 'No disabled startup items were found.' }

    Write-Host ''
    Write-Host 'Blue Ridge Startup App Restore' -ForegroundColor Cyan
    for ($i=0; $i -lt $items.Count; $i++) { Write-Host "[$($i+1)] $($items[$i].Type) - $($items[$i].DisplayName)" }
    Write-Host '[A] Restore all items'
    $choice = Read-Host 'Enter a number or A'

    $selected = if ($choice -match '^[Aa]$') { @($items) } elseif ($choice -match '^\d+$' -and [int]$choice -ge 1 -and [int]$choice -le $items.Count) { @($items[[int]$choice-1]) } else { throw 'Invalid selection.' }
    Write-Host ''
    $selected | Format-Table Type,DisplayName,OriginalPath -AutoSize
    if ((Read-Host 'Type RESTORE to continue') -ne 'RESTORE') { Write-Info 'Restore cancelled'; return }

    $failed = 0
    foreach ($item in $selected) {
        try {
            switch ($item.Type) {
                'Registry' {
                    Restore-RegistryStartup $item
                    Write-Ok "Restored registry startup item: $($item.DisplayName)"
                }
                'Startup Folder' {
                    if (-not $item.OriginalPath) { throw 'Original Startup-folder path is unavailable in startup-review.csv.' }
                    New-Item -ItemType Directory -Path (Split-Path $item.OriginalPath -Parent) -Force | Out-Null
                    if (Test-Path -LiteralPath $item.OriginalPath) { throw 'Destination already exists' }
                    $hash = (Get-FileHash -LiteralPath $item.BackupPath).Hash
                    [IO.File]::Copy($item.BackupPath,$item.OriginalPath,$false)
                    if ((Get-FileHash -LiteralPath $item.OriginalPath).Hash -ne $hash) { throw 'File verification failed' }
                    Remove-Item -LiteralPath $item.BackupPath
                    Remove-CsvRecord -Path $disabledFolderCsv -Keep { $_.BackupPath -ne $item.BackupPath }
                    Write-Ok "Restored Startup-folder item: $($item.DisplayName)"
                }
                'Scheduled Task' {
                    Enable-ScheduledTask -TaskName $item.TaskName -TaskPath $item.TaskPath -ErrorAction Stop | Out-Null
                    if ((Get-ScheduledTask -TaskName $item.TaskName -TaskPath $item.TaskPath -ErrorAction Stop).State -eq 'Disabled') {
                        throw 'Task is still disabled'
                    }
                    Remove-CsvRecord -Path $disabledTaskCsv -Keep { $_.TaskName -ne $item.TaskName -or $_.TaskPath -ne $item.TaskPath }
                    Write-Ok "Enabled scheduled task: $($item.DisplayName)"
                }
            }
        } catch { $failed++; Write-WarnMsg "Could not restore $($item.DisplayName): $($_.Exception.Message)" }
    }
    if ($failed) { throw "$failed restore operations failed. Review retained backups." }
    Write-Ok 'Startup app restore workflow complete.'
}
finally { Stop-Transcript | Out-Null }
