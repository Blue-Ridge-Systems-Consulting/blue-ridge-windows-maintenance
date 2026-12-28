BeforeAll {
    function Read-Tool([string]$Name) {
        $file = @(Get-ChildItem "$PSScriptRoot/../scripts" -Recurse -Filter "blue-ridge-$Name.ps1")
        if ($file.Count -ne 1) { throw "Expected one script for $Name" }
        return [IO.File]::ReadAllText($file[0].FullName)
    }
    function Get-Definition([string]$Source,[string]$Name) {
        $ast = [scriptblock]::Create($Source).Ast
        $definition = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
        },$true)
        if (!$definition) { throw "Missing definition $Name" }
        return [scriptblock]::Create($definition.Extent.Text)
    }
    function Get-Runner([string]$Name) {
        $ast = [scriptblock]::Create((Read-Tool $Name)).Ast
        $literal = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.StringConstantExpressionAst] -and
            $node.StringConstantType -eq 'SingleQuotedHereString'
        },$true))
        if ($literal.Count -ne 1) { throw 'Expected one embedded runner' }
        return $literal[0].Value.Replace('__POLICY__','Required').Replace('__START__','2').Replace('__HOURS__','2')
    }
    $runner = Get-Runner 'windows-update-enforcer-install'
    . (Get-Definition $runner Test-RebootWindow)
    . (Get-Definition $runner Invoke-UpdateRestart)
    . (Get-Definition (Read-Tool 'windows-update-reset') Invoke-CacheReset)
    . (Get-Definition (Read-Tool 'startup-app-checker') Backup-AndRemoveRegistryValue)
    . (Get-Definition (Read-Tool 'outlook-teams-soft-reset') Stop-AppProcesses)
    function Write-BRLog { param($Message) }
}
Describe 'Scheduled runners' {
    It 'parses both embedded PowerShell programs independently' {
        foreach ($name in 'windows-update-enforcer-install','win11-standard-maintenance') {
            $program = Get-Runner $name
            $program | Should -Not -BeNullOrEmpty
            { [void][scriptblock]::Create($program) } | Should -Not -Throw
        }
    }
    It 'allows only selected reboot conditions within the window' {
        $now = [datetime]'2025-01-01T02:00'
        Test-RebootWindow Never $true 1 $now 2 2 | Should -BeFalse
        Test-RebootWindow Required $false 2 $now 2 2 | Should -BeFalse
        Test-RebootWindow Required $true 0 $now 2 2 | Should -BeTrue
        Test-RebootWindow AfterInstall $false 1 $now 2 2 | Should -BeTrue
        Test-RebootWindow Required $true 0 ($now.AddHours(2)) 2 2 | Should -BeFalse
        Test-RebootWindow Required $true 0 ($now.AddHours(-2)) 23 2 | Should -BeTrue
    }
    It 'does not force restart or skip the session check' {
        $runner | Should -Not -Match 'shutdown\.exe .* /f'
        $runner | Should -Match 'Win32_LogonSession -ErrorAction Stop'
        (Read-Tool 'windows-update-enforcer-install') | Should -Match '\$RebootPolicy=.Never.'
    }
}
Describe 'Generated restart control flow' {
    BeforeEach {
        $now = [datetime]'2025-01-01T02:00'
        $calls = [System.Collections.Generic.List[int]]::new()
        $request = { $calls.Add(1) }
        function Get-CimInstance { param($ClassName,$ErrorAction) }
    }
    It 'defers when interactive logon type <Type> exists' -ForEach @(2,7,10,11,12,13 | ForEach-Object { @{Type=$_} }) {
        Mock Get-CimInstance { [pscustomobject]@{LogonType=$Type} }
        Invoke-UpdateRestart Required $true 0 $now 2 2 -Restart $request
        $calls.Count | Should -Be 0
    }
    It 'fails closed if session enumeration fails' {
        Mock Get-CimInstance { throw 'session query failed' }
        { Invoke-UpdateRestart Required $true 0 $now 2 2 -Restart $request } | Should -Throw '*session query failed*'
        $calls.Count | Should -Be 0
    }
    It 'skips session queries and restart outside policy' {
        Mock Get-CimInstance { throw 'unexpected query' }
        Invoke-UpdateRestart Never $true 1 $now 2 2 -Restart $request
        Invoke-UpdateRestart Required $true 1 ($now.AddHours(2)) 2 2 -Restart $request
        $calls.Count | Should -Be 0
    }
    It 'requests exactly one restart for an idle eligible computer' {
        Mock Get-CimInstance { [pscustomobject]@{LogonType=5} }
        Invoke-UpdateRestart Required $true 0 $now 2 2 -Restart $request
        $calls.Count | Should -Be 1
    }
}
Describe 'Windows Update recovery' {
    BeforeEach {
        # Local doubles hide the service cmdlets even on a Windows runner.
        function Stop-Service { param($Name,$ErrorAction) }
        function Start-Service { param($Name,$ErrorAction) }
        function Get-Service { param($Name,$ErrorAction) }
        $state = @([pscustomobject]@{Name='alpha';State='Running'},[pscustomobject]@{Name='beta';State='Stopped'})
        $service = [pscustomobject]@{Status='Stopped'}
        $service | Add-Member ScriptMethod WaitForStatus { param($Status,$Timeout) }
        Mock Get-Service { $service }
        Mock Start-Service {}
        Mock Stop-Service {}
        Mock Rename-Item { throw 'rename failed' }
        New-Item -Path "$TestDrive/SoftwareDistribution" -ItemType Directory -Force | Out-Null
    }
    It 'recovers previously running services on rename failure' {
        { Invoke-CacheReset @('alpha','beta') $state $TestDrive stamp $TestDrive @{} } | Should -Throw '*rename failed*'
        Should -Invoke Start-Service -Exactly -Times 1 -ParameterFilter { $Name -eq 'alpha' }
        Should -Invoke Start-Service -Exactly -Times 0 -ParameterFilter { $Name -eq 'beta' }
    }
    It 'never renames caches after a failed stop' {
        Mock Stop-Service { throw 'stop failed' }
        { Invoke-CacheReset @('alpha','beta') $state $TestDrive stamp $TestDrive @{} } | Should -Throw '*stop failed*'
        Should -Invoke Rename-Item -Times 0
    }
}
Describe 'User data' {
    It 'preserves startup entries after backup failure' {
        $key = [pscustomobject]@{}
        $key | Add-Member ScriptMethod GetValueKind { 'ExpandString' }
        $key | Add-Member ScriptMethod GetValue { 'app' }
        Mock Get-Item { $key }
        Mock Join-Path { 'TestDrive:/backup' } -ParameterFilter { $Path -like 'HKCU:*' }
        Mock New-Item { throw 'backup failed' } -ParameterFilter { $Path -like 'TestDrive:*' }
        Mock Remove-ItemProperty {}
        { Backup-AndRemoveRegistryValue test 'HKCU:\test' app } | Should -Throw '*backup failed*'
        Should -Invoke Remove-ItemProperty -Times 0
    }
    It 'leaves another user application alone' {
        function Get-CimInstance { param($ClassName,$Filter,$ErrorAction) [pscustomobject]@{LocalPath='profile';SID='A'} }
        function Invoke-CimMethod { param($InputObject,$MethodName,$ErrorAction) @{ReturnValue=0;Sid='B'} }
        Mock Get-Process { [pscustomobject]@{Id=42} }
        Mock Stop-Process {}
        Mock Start-Sleep {}
        Stop-AppProcesses -ProfilePath profile
        Should -Invoke Stop-Process -Times 0
    }
}
Describe 'Additional safeguards' {
    BeforeAll {
        . (Get-Definition (Read-Tool 'startup-app-restore') Restore-RegistryStartup)
        . (Get-Definition (Read-Tool 'print-queue-cleaner') Invoke-SpoolCleanup)
    }
    It 'does not clear jobs after a spooler stop failure' {
        function Stop-Service { param($Name,$ErrorAction) throw 'cannot stop' }
        function Start-Service { param($Name,$ErrorAction) }
        function Clear-SpoolFolder { throw 'unexpected cleanup' }
        $spooler = [pscustomobject]@{}
        $spooler | Add-Member ScriptMethod WaitForStatus { param($Status,$Timeout) }
        Mock Clear-SpoolFolder {}
        Mock Start-Service {}
        { Invoke-SpoolCleanup $spooler } | Should -Throw '*cannot stop*'
        Should -Invoke Clear-SpoolFolder -Times 0
        Should -Invoke Start-Service -Times 1
    }
    It 'retains a backup when registry readback differs' {
        $item = @{OriginalPath=$TestDrive;OriginalName='example';OriginalCommand='%ROOT%\app';Kind='ExpandString';BackupPath="$TestDrive/backup"}
        $key = [pscustomobject]@{}
        $key | Add-Member ScriptMethod GetValueNames { @() }
        $key | Add-Member ScriptMethod GetValueKind { 'String' }
        Mock Get-Item { $key } -ParameterFilter { $LiteralPath -eq $TestDrive }
        Mock New-ItemProperty {}
        Mock Remove-Item {} -ParameterFilter { $Path -eq "$TestDrive/backup" }
        { Restore-RegistryStartup $item } | Should -Throw '*could not be verified*'
        Should -Invoke New-ItemProperty -Times 1 -ParameterFilter { $PropertyType -eq 'ExpandString' }
        Should -Invoke Remove-Item -Times 0 -ParameterFilter { $Path -eq "$TestDrive/backup" }
    }
    It 'keeps unattended cleanup away from browsers in use and recovery files' {
        $maintenance = Get-Runner 'win11-standard-maintenance'
        $maintenance | Should -Not -Match 'Stop-Process|Clear-RecycleBin|cleanmgr\.exe'
        $maintenance | Should -Match 'Get-Process msedge'
    }
    It 'previews a diagnostic without invoking it or creating a report' {
        $out = Join-Path $TestDrive 'preview.json'
        & "$PSScriptRoot/../scripts/Invoke-BlueRidgeDiagnostic.ps1" -Name pending-reboot-check -LogPath $out -WhatIf
        Test-Path $out | Should -BeFalse
    }
    It 'rejects repair paths in the diagnostic launcher' {
        { & "$PSScriptRoot/../scripts/Invoke-BlueRidgeDiagnostic.ps1" -Name '../repair/anything' } | Should -Throw
    }
}
Describe 'Native command status and optional features' {
    It 'rejects unsuccessful native commands' {
        . (Get-Definition (Read-Tool 'network-fuzz-buster') Invoke-BRCommand)
        $engine = (Get-Process -Id $PID).Path
        { Invoke-BRCommand test { & $engine -NoProfile -NonInteractive -Command 'exit 17' } } | Should -Throw '*17*'
    }
    It 'does not treat an absent Defender property as disabled' {
        . (Get-Definition (Read-Tool 'defender-health-check') Get-OptionalProperty)
        Get-OptionalProperty ([pscustomobject]@{}) AMRunningMode | Should -BeNullOrEmpty
        Get-OptionalProperty ([pscustomobject]@{AMRunningMode='Passive'}) AMRunningMode | Should -Be 'Passive'
    }
}
Describe 'Diagnostic summaries' {
    It 'writes matching JSON and preserves partial collection status' {
        $entry = Join-Path $TestDrive 'Invoke-BlueRidgeDiagnostic.ps1'
        Copy-Item "$PSScriptRoot/../scripts/Invoke-BlueRidgeDiagnostic.ps1" $entry
        $dir = New-Item -ItemType Directory -Path "$TestDrive/diagnostics"
        Set-Content "$dir/blue-ridge-fixture.ps1" "Write-Host 'details'; Write-Warning 'partial collection'"
        $output = & $entry -Name fixture -Json -LogPath "$TestDrive/result.json"
        $LASTEXITCODE | Should -Be 2
        ($output | ConvertFrom-Json).Execution | Should -Be 'CompletedWithWarnings'
        (Get-Content "$TestDrive/result.json" -Raw | ConvertFrom-Json).Warnings | Should -Be 1
    }
}

Describe 'Domain trust stop conditions' {
    BeforeAll {
        . (Get-Definition (Read-Tool 'host-domain-trust-repair') Repair-SecureChannel)
        $ast = [scriptblock]::Create((Read-Tool 'dc-domain-trust-repair')).Ast
        $assignment = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$remoteScript'
        },$true)
        $remote = [scriptblock]::Create($assignment.Right.Expression.ScriptBlock.EndBlock.Extent.Text)
        function Get-CimInstance { param($ClassName) @{DomainRole=1;Domain='example.test';PartOfDomain=$true} }
        function Resolve-DnsName { param($Name,$ErrorAction) }
        function w32tm { Set-Variable -Scope 1 -Name LASTEXITCODE -Value 0 }
        function Restart-Service { throw 'Unexpected Netlogon restart' }
        function klist.exe { throw 'Unexpected purge' }
        function gpupdate.exe { throw 'Unexpected update' }
        function Test-ComputerSecureChannel {
            param($Server,[switch]$Repair,$Credential,[switch]$Verbose,$ErrorAction)
            if ($Repair) { $attempts.Add('repair'); return $outcome }
            if ($unknown) { throw 'status unavailable' }
            return $healthy
        }
    }
    BeforeEach {
        $attempts = [Collections.Generic.List[string]]::new()
        $healthy = $false
        $unknown = $false
        $outcome = $false
        Mock Start-Sleep {}
        Mock Restart-Service {}
    }
    It 'never appends success to a false host result' {
        { Repair-SecureChannel } | Should -Throw '*repair failed*'
        $outcome = $true
        $result = Repair-SecureChannel -DomainController dc
        $result | Should -BeOfType bool
        $result | Should -BeTrue
    }
    It 'leaves a healthy remote channel alone' {
        $healthy = $true
        $result = & $remote dc $null example.test
        $result.AfterHealthy | Should -BeTrue
        $attempts.Count | Should -Be 0
        Should -Invoke Restart-Service -Times 0
    }
    It 'fails closed when the remote test cannot run' {
        $unknown = $true
        { & $remote dc $null example.test } | Should -Throw '*status unavailable*'
        $attempts.Count | Should -Be 0
        Should -Invoke Restart-Service -Times 0
    }
    It 'does not restart Netlogon on failed remote repair' {
        $result = & $remote dc $null example.test
        $result.AfterHealthy | Should -BeFalse
        $attempts.Count | Should -Be 1
        Should -Invoke Restart-Service -Times 0
    }
}

Describe 'Installation recovery and policy preservation' {
    BeforeAll {
        . (Get-Definition (Read-Tool 'windows-update-enforcer-install') Install-UpdateRunner)
        . (Get-Definition (Read-Tool 'startup-app-restore') Get-FolderBackups)
    }
    It 'restores exact runner bytes when registration fails' {
        $path = Join-Path $TestDrive 'existing.ps1'
        [IO.File]::WriteAllBytes($path,[byte[]](1,2,3,4))
        { Install-UpdateRunner $path 'new' { throw 'registration failed' } } | Should -Throw '*registration failed*'
        [IO.File]::ReadAllBytes($path) -join ',' | Should -Be '1,2,3,4'
        @(Get-ChildItem "$path.*").Count | Should -Be 0
    }
    It 'leaves no orphan runner after failed first registration' {
        $path = Join-Path $TestDrive 'absent.ps1'
        { Install-UpdateRunner $path 'new' { throw 'registration failed' } } | Should -Throw '*registration failed*'
        Test-Path $path | Should -BeFalse
    }
    It 'keeps the new runner on success' {
        $path = Join-Path $TestDrive 'success.ps1'
        Set-Content $path old
        Install-UpdateRunner $path 'new' {}
        [IO.File]::ReadAllText($path) | Should -Be 'new'
        @(Get-ChildItem "$path.*").Count | Should -Be 0
    }
    It 'uses immediate non-forced requests only after opt-in' {
        foreach ($tool in 'host-domain-trust-repair','network-fuzz-buster') {
            $source = Read-Tool $tool
            $source | Should -Match '\$reboot -eq "REBOOT"'
            $source | Should -Match '(?m)^\s*shutdown\.exe /r /t 0\s*$'
            $source | Should -Not -Match 'shutdown\.exe .*?/(f|t [1-9])'
        }
    }
    It 'leaves update and time startup configuration alone' {
        (Read-Tool 'business-workstation-baseline') | Should -Not -Match 'Set-Service.*(bits|wuauserv)'
        (Read-Tool 'time-sync-repair') | Should -Not -Match 'Set-Service'
    }
    It 'combines legacy and current backups once without guessing a conflicting path' {
        $disabledFolder = (New-Item -ItemType Directory (Join-Path $TestDrive 'items')).FullName
        $disabledFolderCsv = Join-Path $TestDrive 'current.csv'
        $reviewCsv = Join-Path $TestDrive 'review.csv'
        $current = Join-Path $disabledFolder 'current.lnk'
        Set-Content $current new
        Set-Content (Join-Path $disabledFolder '20260101-010101-old.lnk') old
        $record = [pscustomobject]@{Name='current.lnk';BackupPath=$current;OriginalPath='current'}
        @($record,$record) | Export-Csv $disabledFolderCsv -NoTypeInformation
        'one','two' | ForEach-Object { [pscustomobject]@{Name='old.lnk';Source='Startup Folder';Path=$_} } | Export-Csv $reviewCsv -NoTypeInformation
        $items = @(Get-FolderBackups)
        $items.Count | Should -Be 2
        ($items | Where-Object OriginalName -eq 'old.lnk').OriginalPath | Should -BeNullOrEmpty
        ($items | Where-Object OriginalName -eq 'current.lnk').OriginalPath | Should -Be 'current'
    }
}
