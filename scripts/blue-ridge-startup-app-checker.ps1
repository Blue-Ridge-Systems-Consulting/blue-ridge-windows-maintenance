<#
.SYNOPSIS
Review-first startup audit and disable workflow
.EXAMPLE
.\scripts\blue-ridge-startup-app-checker.ps1 -WhatIf
.DESCRIPTION
Blue Ridge Startup App Checker

Purpose:
- Show startup apps/programs in a reviewable CSV
- Add a Disable column where the admin enters Y or N
- Disable only items marked Y after a second confirmation
- Avoid touching Windows services
- Avoid aggressive changes
- Preserve disabled startup items in backup locations where practical

Checks:
- HKCU Run
- HKCU RunOnce
- HKLM Run
- HKLM RunOnce
- HKLM WOW6432Node Run
- Current user Startup folder
- All Users Startup folder
- Scheduled Tasks with Logon or Startup triggers, excluding Microsoft\Windows tasks

Does not check/disable:
- Windows services
- Drivers
- Security products
- Browser extensions
- Store app background permissions
#>

#requires -RunAsAdministrator
#requires -Version 5.1

[CmdletBinding(SupportsShouldProcess)]
param([switch]$ReportOnly)
if (!$PSCmdlet.ShouldProcess($env:COMPUTERNAME,'Run interactive app-checker workflow')) { return }
$ErrorActionPreference = "Continue"

$BRRoot = "C:\ProgramData\BlueRidge"
$ToolRoot = "$BRRoot\StartupAppChecker"
$LogDir = "$BRRoot\Logs"
$LogFile = "$LogDir\startup-app-checker.log"
$ReviewCsv = "$ToolRoot\startup-review.csv"
$DisabledStartupFolder = "$ToolRoot\DisabledStartupItems"
$DisabledFolderCsv = "$ToolRoot\disabled-startup-folder-items.csv"
$DisabledTaskCsv = "$ToolRoot\disabled-scheduled-tasks.csv"

New-Item -ItemType Directory -Force -Path $BRRoot, $ToolRoot, $LogDir, $DisabledStartupFolder | Out-Null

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

function New-SafeId {
    param([string]$Text)

    $safe = $Text -replace '[^a-zA-Z0-9_\-]', '_'
    if ($safe.Length -gt 80) {
        $safe = $safe.Substring(0, 80)
    }
    return $safe
}

function Get-RegistryStartupItems {
    $items = @()

    $registryTargets = @(
        @{
            Hive = "HKCU"
            Path = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
            Scope = "Current User"
        },
        @{
            Hive = "HKCU"
            Path = "HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce"
            Scope = "Current User RunOnce"
        },
        @{
            Hive = "HKLM"
            Path = "HKLM:\Software\Microsoft\Windows\CurrentVersion\Run"
            Scope = "All Users"
        },
        @{
            Hive = "HKLM"
            Path = "HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce"
            Scope = "All Users RunOnce"
        },
        @{
            Hive = "HKLM"
            Path = "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run"
            Scope = "All Users 32-bit"
        }
    )

    foreach ($target in $registryTargets) {
        if (-not (Test-Path $target.Path)) {
            continue
        }

        try {
            $props = Get-ItemProperty -Path $target.Path
            $propertyNames = $props.PSObject.Properties |
                Where-Object {
                    $_.Name -notin @(
                        "PSPath",
                        "PSParentPath",
                        "PSChildName",
                        "PSDrive",
                        "PSProvider"
                    )
                }

            foreach ($prop in $propertyNames) {
                $id = "REG|$($target.Hive)|$($target.Path)|$($prop.Name)"

                $items += [PSCustomObject]@{
                    Disable = "N"
                    Id = $id
                    Name = $prop.Name
                    Source = "Registry"
                    Scope = $target.Scope
                    Command = [string]$prop.Value
                    Path = $target.Path
                    Action = "Set Disable to Y to remove startup registry value after backing it up"
                }
            }
        } catch {
            Write-BRLog "Could not read registry startup path $($target.Path): $($_.Exception.Message)"
        }
    }

    return $items
}

function Get-StartupFolderItems {
    $items = @()

    $startupFolders = @(
        @{
            Scope = "Current User"
            Path = [Environment]::GetFolderPath("Startup")
        },
        @{
            Scope = "All Users"
            Path = [Environment]::GetFolderPath("CommonStartup")
        }
    )

    foreach ($folder in $startupFolders) {
        if ([string]::IsNullOrWhiteSpace($folder.Path) -or -not (Test-Path $folder.Path)) {
            continue
        }

        try {
            $files = Get-ChildItem -Path $folder.Path -File -Force -ErrorAction SilentlyContinue

            foreach ($file in $files) {
                $id = "FOLDER|$($folder.Scope)|$($file.FullName)"

                $items += [PSCustomObject]@{
                    Disable = "N"
                    Id = $id
                    Name = $file.Name
                    Source = "Startup Folder"
                    Scope = $folder.Scope
                    Command = $file.FullName
                    Path = $file.FullName
                    Action = "Set Disable to Y to move this startup item to the Blue Ridge disabled folder"
                }
            }
        } catch {
            Write-BRLog "Could not read startup folder $($folder.Path): $($_.Exception.Message)"
        }
    }

    return $items
}

function Get-StartupScheduledTasks {
    $items = @()

    try {
        $tasks = Get-ScheduledTask -ErrorAction SilentlyContinue |
            Where-Object {
                $_.State -ne "Disabled" -and
                $_.TaskPath -notlike "\Microsoft\Windows\*" -and
                (
                    $_.Triggers.TriggerType -contains "Logon" -or
                    $_.Triggers.TriggerType -contains "Startup"
                )
            }

        foreach ($task in $tasks) {
            $taskName = $task.TaskName
            $taskPath = $task.TaskPath
            $fullTaskName = "$taskPath$taskName"

            $actionsText = ($task.Actions | ForEach-Object {
                $exe = $_.Execute
                $actionArguments = $_.Arguments
                "$exe $actionArguments".Trim()
            }) -join " ; "

            $triggerText = ($task.Triggers | ForEach-Object {
                $_.TriggerType
            }) -join ", "

            $id = "TASK|$taskPath|$taskName"

            $items += [PSCustomObject]@{
                Disable = "N"
                Id = $id
                Name = $taskName
                Source = "Scheduled Task"
                Scope = "Task Scheduler"
                Command = $actionsText
                Path = $fullTaskName
                Action = "Set Disable to Y to disable this scheduled task. Triggers: $triggerText"
            }
        }
    } catch {
        Write-BRLog "Could not read scheduled startup tasks: $($_.Exception.Message)"
    }

    return $items
}

function Backup-AndRemoveRegistryValue {
    param(
        [string]$Name,
        [string]$Path,
        [string]$Command
    )

    try {
        $backupRoot = $null

        if ($Path -like "HKCU:*") {
            $backupRoot = "HKCU:\Software\BlueRidge\DisabledStartup"
        } elseif ($Path -like "HKLM:*") {
            $backupRoot = "HKLM:\Software\BlueRidge\DisabledStartup"
        } else {
            Write-BRLog "Unknown registry hive for $Name at $Path"
            return
        }

        $ErrorActionPreference = 'Stop'
        $source = Get-Item -LiteralPath $Path
        $kind = $source.GetValueKind($Name).ToString()
        if ($kind -notin 'String','ExpandString') { throw 'Unsupported registry type' }
        $raw = $source.GetValue($Name,$null,'DoNotExpandEnvironmentNames')
        if ($null -eq $raw -or $source.GetValue($Name) -cne $Command) { throw 'Entry changed since review' }
        $backupPath = Join-Path $backupRoot ([guid]::NewGuid().ToString())
        New-Item -Path $backupPath -Force | Out-Null
        $fields = @{ OriginalPath=$Path; OriginalName=$Name; OriginalCommand=$raw
            OriginalKind=$kind; DisabledOn=(Get-Date).ToString('o') }
        foreach ($field in $fields.Keys) {
            New-ItemProperty -LiteralPath $backupPath -Name $field -Value $fields[$field] -PropertyType String | Out-Null
        }
        $copy = Get-ItemProperty -LiteralPath $backupPath
        foreach ($field in $fields.Keys) {
            if ($copy.$field -cne $fields[$field]) { throw "Backup verification failed for $field" }
        }
        $source = Get-Item -LiteralPath $Path -ErrorAction Stop
        if ($source.GetValue($Name,$null,'DoNotExpandEnvironmentNames') -cne $raw -or
            $source.GetValueKind($Name).ToString() -ne $kind) { throw 'Registry key changed during backup' }
        if ($Name -match '[*?\[\]]') { throw 'Registry name requires manual handling' }
        Remove-ItemProperty -LiteralPath $Path -Name $Name -Force -ErrorAction Stop
        if ($source.GetValueNames() -contains $Name) { throw 'Registry removal did not verify' }

        Write-BRLog "Disabled registry startup item: $Name"
    } catch {
        Write-BRLog "Failed to disable registry startup item $Name : $($_.Exception.Message)"
        throw
    }
}

function Move-StartupFolderItem {
    param(
        [string]$Name,
        [string]$Path
    )

    try {
        if (-not (Test-Path $Path)) {
            Write-BRLog "Startup folder item no longer exists: $Path"
            return
        }

        $timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
        $destName = "$timestamp-$Name"
        $destPath = Join-Path $DisabledStartupFolder $destName

        if (Test-Path -LiteralPath $destPath) { throw 'Backup already exists' }
        $ErrorActionPreference = 'Stop'
        $hash = (Get-FileHash -LiteralPath $Path).Hash
        [IO.File]::Copy($Path,$destPath,$false)
        if ((Get-FileHash -LiteralPath $destPath).Hash -ne $hash) { throw 'Backup mismatch' }

        [pscustomobject]@{
            Name = $Name
            OriginalPath = $Path
            BackupPath = $destPath
            DisabledOn = (Get-Date).ToString("o")
        } | Export-Csv -Path $DisabledFolderCsv -NoTypeInformation -Encoding UTF8 -Append

        if (!(Import-Csv $DisabledFolderCsv | Where-Object { $_.BackupPath -eq $destPath -and $_.OriginalPath -eq $Path })) {
            throw 'Backup metadata unavailable'
        }
        if ((Get-FileHash -LiteralPath $Path).Hash -ne $hash) { throw 'File changed during backup' }
        Remove-Item -LiteralPath $Path -ErrorAction Stop
        Write-BRLog "Moved startup folder item to disabled folder: $Path -> $destPath"
    } catch {
        Write-BRLog "Failed to move startup folder item $Path : $($_.Exception.Message)"
        throw
    }
}

function Disable-StartupScheduledTask {
    param([string]$Path)

    try {
        $normalized = $Path.Trim()
        $lastSlash = $normalized.LastIndexOf("\")

        if ($lastSlash -lt 0) {
            Write-BRLog "Could not parse scheduled task path: $Path"
            return
        }

        $taskPath = $normalized.Substring(0, $lastSlash + 1)
        $taskName = $normalized.Substring($lastSlash + 1)

        $ErrorActionPreference='Stop'
        $task = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop
        if ($task.State -eq 'Disabled') { throw 'Task is already disabled' }
        Export-ScheduledTask -TaskName $taskName -TaskPath $taskPath |
            Set-Content (Join-Path $ToolRoot "task-$([guid]::NewGuid()).xml") -Encoding Unicode
        [pscustomobject]@{
            TaskName = $taskName
            TaskPath = $taskPath
            OriginalPath = $Path
            DisabledOn = (Get-Date).ToString("o")
        } | Export-Csv -Path $DisabledTaskCsv -NoTypeInformation -Encoding UTF8 -Append
        Disable-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop | Out-Null
        Write-BRLog "Disabled scheduled task: $Path"
    } catch {
        Write-BRLog "Failed to disable scheduled task $Path : $($_.Exception.Message)"
        throw
    }
}

Write-BRLog "=== Blue Ridge Startup App Checker started ==="

Write-BRLog "Collecting startup registry entries."
$registryItems = Get-RegistryStartupItems

Write-BRLog "Collecting startup folder entries."
$folderItems = Get-StartupFolderItems

Write-BRLog "Collecting scheduled tasks with logon/startup triggers."
$taskItems = Get-StartupScheduledTasks

$allItems = @()
$allItems += $registryItems
$allItems += $folderItems
$allItems += $taskItems

if (-not $allItems -or $allItems.Count -eq 0) {
    Write-BRLog "No startup items found."
    Write-Host ""
    Write-Host "No startup items found."
    exit 0
}

$allItems |
    Sort-Object Source, Scope, Name |
    Export-Csv -Path $ReviewCsv -NoTypeInformation -Encoding UTF8

Write-BRLog "Startup review CSV created: $ReviewCsv"
if ($ReportOnly) { return }

Write-Host ""
Write-Host "============================================================"
Write-Host "Blue Ridge Startup App Checker"
Write-Host "============================================================"
Write-Host ""
Write-Host "A review file has been created:"
Write-Host "    $ReviewCsv"
Write-Host ""
Write-Host "In the Disable column, put:"
Write-Host "    Y = disable that startup item"
Write-Host "    N = leave it alone"
Write-Host ""
Write-Host "Save the file in Notepad when finished."
Write-Host "Then return to this PowerShell window and press Enter."
Write-Host ""
Write-Host "This script does not disable services."
Write-Host "============================================================"
Write-Host ""

Start-Process notepad.exe -ArgumentList "`"$ReviewCsv`"" -Wait

Read-Host "Press Enter after saving the CSV review file"

Write-BRLog "Reading review decisions from CSV."

try {
    $decisions = Import-Csv -Path $ReviewCsv
} catch {
    Write-BRLog "Could not read review CSV: $($_.Exception.Message)"
    exit 1
}

$toDisable = $decisions | Where-Object {
    $_.Disable -match '^(Y|y|Yes|YES|yes)$'
}

if (-not $toDisable -or $toDisable.Count -eq 0) {
    Write-BRLog "No startup items were marked for disable."
    Write-Host ""
    Write-Host "No items marked Y. Nothing disabled."
    exit 0
}

Write-Host ""
Write-Host "The following startup items were marked for disable:"
Write-Host ""

$toDisable |
    Select-Object Name, Source, Scope, Command |
    Format-Table -AutoSize

Write-Host ""
$confirm = Read-Host "Type DISABLE to confirm disabling these startup items"

if ($confirm -ne "DISABLE") {
    Write-BRLog "Admin did not confirm disable operation. Exiting."
    Write-Host "No changes made."
    exit 0
}

foreach ($decision in $toDisable) {
    $match = @($allItems | Where-Object { $_.Id -ceq $decision.Id -and $_.Source -ceq $decision.Source -and
        $_.Path -ceq $decision.Path -and $_.Name -ceq $decision.Name -and $_.Command -ceq $decision.Command })
    if ($match.Count -ne 1) { throw 'Review CSV does not match original inventory' }
    $item = $match[0]
    switch ($item.Source) {
        "Registry" {
            Backup-AndRemoveRegistryValue `
                -Name $item.Name `
                -Path $item.Path `
                -Command $item.Command
        }

        "Startup Folder" {
            Move-StartupFolderItem `
                -Name $item.Name `
                -Path $item.Path
        }

        "Scheduled Task" {
            Disable-StartupScheduledTask `
                -Path $item.Path
        }

        default {
            Write-BRLog "Unknown startup source for item $($item.Name): $($item.Source)"
        }
    }
}

Write-BRLog "=== Blue Ridge Startup App Checker completed ==="

Write-Host ""
Write-Host "============================================================"
Write-Host "Startup App Checker completed."
Write-Host ""
Write-Host "Review CSV:"
Write-Host "    $ReviewCsv"
Write-Host ""
Write-Host "Log:"
Write-Host "    $LogFile"
Write-Host ""
Write-Host "Moved startup folder items are stored here:"
Write-Host "    $DisabledStartupFolder"
Write-Host ""
Write-Host "Registry startup backups are stored under:"
Write-Host "    HKCU:\Software\BlueRidge\DisabledStartup"
Write-Host "    HKLM:\Software\BlueRidge\DisabledStartup"
Write-Host "============================================================"
