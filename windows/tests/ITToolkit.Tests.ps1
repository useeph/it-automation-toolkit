#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
    Unit tests for windows/ITToolkit.psm1.
    Every OS interaction is mocked, so these tests run on Windows (PS 5.1 / 7)
    and on Linux (pwsh in the mcr.microsoft.com/powershell container) without
    creating users, touching the registry or querying Windows Update.
#>

BeforeAll {
    # Windows-only cmdlets do not exist on Linux pwsh; Pester can only mock commands
    # that exist, so define inert stubs when they are missing.
    $stubs = @{
        'Get-LocalUser'        = 'param([string]$Name)'
        'Get-LocalGroup'       = 'param([string]$Name)'
        'New-LocalUser'        = 'param([string]$Name, [securestring]$Password, [string]$FullName, [string]$Description, [switch]$PasswordNeverExpires)'
        'Add-LocalGroupMember' = 'param([string]$Group, [string[]]$Member)'
        'Get-CimInstance'      = 'param([string]$ClassName, [string]$Filter)'
        'Get-Acl'              = 'param([string]$Path)'
        'Set-Acl'              = 'param([string]$Path, [object]$AclObject)'
    }
    foreach ($name in $stubs.Keys) {
        if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
            $body = $stubs[$name] + "`n throw '$name stub called without a mock'"
            Set-Item -Path "function:global:$name" -Value ([scriptblock]::Create($body))
        }
    }

    Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'ITToolkit.psm1') -Force
}

AfterAll {
    Remove-Module ITToolkit -ErrorAction SilentlyContinue
}

Describe 'New-ITRandomPassword' {
    It 'returns a read-only SecureString of the requested length' {
        $s = New-ITRandomPassword -Length 24
        $s | Should -BeOfType ([System.Security.SecureString])
        $s.Length | Should -Be 24
        $s.IsReadOnly() | Should -BeTrue
    }

    It 'always contains upper, lower, digit and symbol characters' {
        1..25 | ForEach-Object {
            $plain = ConvertFrom-ITSecureString (New-ITRandomPassword -Length 12)
            $plain | Should -MatchExactly '[A-Z]'
            $plain | Should -MatchExactly '[a-z]'
            $plain | Should -Match '[0-9]'
            $plain | Should -Match '[^A-Za-z0-9]'
        }
    }

    It 'does not use ambiguous characters' {
        $plain = -join (1..20 | ForEach-Object { ConvertFrom-ITSecureString (New-ITRandomPassword -Length 64) })
        $plain | Should -Not -MatchExactly '[0O1lI]'
    }

    It 'produces unique values' {
        $values = 1..50 | ForEach-Object { ConvertFrom-ITSecureString (New-ITRandomPassword) }
        ($values | Sort-Object -Unique).Count | Should -Be 50
    }

    It 'rejects lengths below 12' {
        { New-ITRandomPassword -Length 8 } | Should -Throw
    }
}

Describe 'Test-ITUserName' {
    It 'accepts <Name>' -ForEach @(
        @{ Name = 'jdoe' }, @{ Name = 'j.doe' }, @{ Name = 'svc-backup01' }, @{ Name = 'a' * 20 }
    ) {
        Test-ITUserName -UserName $Name | Should -BeTrue
    }

    It 'rejects "<Name>"' -ForEach @(
        @{ Name = '' }, @{ Name = '   ' }, @{ Name = 'a' * 21 }, @{ Name = 'bad/name' },
        @{ Name = 'bad:name' }, @{ Name = 'user@corp' }, @{ Name = '...' }, @{ Name = 'trailing.' }
    ) {
        Test-ITUserName -UserName $Name | Should -BeFalse
    }
}

Describe 'ConvertTo-ITInstallDate' {
    It 'converts yyyyMMdd' { ConvertTo-ITInstallDate '20240131' | Should -Be '2024-01-31' }
    It 'returns null for invalid dates' { ConvertTo-ITInstallDate '20241399' | Should -BeNullOrEmpty }
    It 'returns null for garbage' { ConvertTo-ITInstallDate 'yesterday' | Should -BeNullOrEmpty }
    It 'returns null for null' { ConvertTo-ITInstallDate $null | Should -BeNullOrEmpty }
}

Describe 'Get-ITSoftwareInventory' {
    BeforeAll {
        Mock -ModuleName ITToolkit Get-ItemProperty -ParameterFilter { $Path -like 'HKLM:\SOFTWARE\Microsoft\*' } -MockWith {
            @(
                [pscustomobject]@{ PSChildName = '{AAA}'; DisplayName = '7-Zip 23.01 (x64)'; DisplayVersion = '23.01'; Publisher = 'Igor Pavlov'; InstallDate = '20240115' },
                [pscustomobject]@{ PSChildName = '{BBB}'; DisplayName = 'Hidden Runtime'; DisplayVersion = '1.0'; SystemComponent = 1 },
                [pscustomobject]@{ PSChildName = 'KB500001'; DisplayName = 'Security Update for Foo'; ParentKeyName = 'Foo' },
                [pscustomobject]@{ PSChildName = '{CCC}'; DisplayVersion = '9.9' },
                [pscustomobject]@{ PSChildName = '{DDD}'; DisplayName = 'Git'; DisplayVersion = '2.45.1'; Publisher = 'The Git Development Community'; InstallDate = 'bogus' },
                [pscustomobject]@{ PSChildName = '{DDD2}'; DisplayName = 'Git'; DisplayVersion = '2.45.1'; Publisher = 'The Git Development Community' }
            )
        }
        Mock -ModuleName ITToolkit Get-ItemProperty -ParameterFilter { $Path -like 'HKLM:\SOFTWARE\WOW6432Node\*' } -MockWith {
            @([pscustomobject]@{ PSChildName = '{EEE}'; DisplayName = 'Legacy App'; DisplayVersion = '5.2'; Publisher = 'Contoso'; InstallDate = '20190302' })
        }
        Mock -ModuleName ITToolkit Get-ItemProperty -ParameterFilter { $Path -like 'HKCU:\*' } -MockWith {
            @([pscustomobject]@{ PSChildName = 'UserApp'; DisplayName = 'Per-user App'; DisplayVersion = '1.2.3' })
        }
    }

    It 'returns only real products from both 64-bit and 32-bit keys' {
        $inv = @(Get-ITSoftwareInventory)
        $inv.Name | Should -Be @('7-Zip 23.01 (x64)', 'Git', 'Legacy App')
    }

    It 'tags architecture and scope' {
        $inv = Get-ITSoftwareInventory
        ($inv | Where-Object Name -eq 'Legacy App').Architecture | Should -Be 'x86'
        ($inv | Where-Object Name -eq 'Git').Architecture | Should -Be 'x64'
        ($inv | Where-Object Name -eq 'Git').Scope | Should -Be 'Machine'
    }

    It 'normalises install dates' {
        $inv = Get-ITSoftwareInventory
        ($inv | Where-Object Name -like '7-Zip*').InstallDate | Should -Be '2024-01-15'
        ($inv | Where-Object Name -eq 'Git').InstallDate | Should -BeNullOrEmpty
    }

    It 'includes the current user hive only when asked' {
        (Get-ITSoftwareInventory).Name | Should -Not -Contain 'Per-user App'
        (Get-ITSoftwareInventory -IncludeCurrentUser).Name | Should -Contain 'Per-user App'
    }

    It 'converts cleanly to JSON and CSV' {
        $inv = Get-ITSoftwareInventory
        { $inv | ConvertTo-Json -Depth 4 | ConvertFrom-Json } | Should -Not -Throw
        ($inv | ConvertTo-Csv -NoTypeInformation)[0] | Should -Match '"Name","Version","Publisher","InstallDate","Architecture","Scope","RegistryKey"'
    }
}

Describe 'Get-ITDiskStatus' {
    BeforeAll {
        Mock -ModuleName ITToolkit Get-CimInstance {
            @(
                [pscustomobject]@{ DeviceID = 'C:'; Size = 100GB; FreeSpace = 50GB },
                [pscustomobject]@{ DeviceID = 'D:'; Size = 100GB; FreeSpace = 15GB },
                [pscustomobject]@{ DeviceID = 'E:'; Size = 100GB; FreeSpace = 5GB },
                [pscustomobject]@{ DeviceID = 'F:'; Size = 0; FreeSpace = 0 }
            )
        }
    }

    It 'classifies disks against thresholds' {
        $r = Get-ITDiskStatus -WarnFreePercent 20 -CritFreePercent 10
        ($r | Where-Object name -eq 'disk:C:').status | Should -Be 'ok'
        ($r | Where-Object name -eq 'disk:D:').status | Should -Be 'warning'
        ($r | Where-Object name -eq 'disk:E:').status | Should -Be 'critical'
    }

    It 'skips zero-size volumes' {
        (Get-ITDiskStatus).name | Should -Not -Contain 'disk:F:'
    }

    It 'reports free percentage and GB' {
        $d = Get-ITDiskStatus | Where-Object name -eq 'disk:D:'
        $d.free_pct | Should -Be 15
        $d.free_gb | Should -Be 15
    }

    It 'queries only local fixed disks' {
        $null = Get-ITDiskStatus
        Should -Invoke -ModuleName ITToolkit Get-CimInstance -ParameterFilter { $Filter -eq 'DriveType=3' }
    }
}

Describe 'Get-ITUpdateStatus' {
    It 'is ok when nothing is pending' {
        Mock -ModuleName ITToolkit Invoke-ITUpdateSearch { @() }
        $r = Get-ITUpdateStatus
        $r.status | Should -Be 'ok'
        $r.pending | Should -Be 0
    }

    Context 'with pending updates' {
        BeforeAll {
            Mock -ModuleName ITToolkit Invoke-ITUpdateSearch {
                @(
                    [pscustomobject]@{ Title = '2024-06 Cumulative Update'; Severity = 'Critical'; Categories = @('Security Updates') },
                    [pscustomobject]@{ Title = 'Defender definitions'; Severity = $null; Categories = @('Definition Updates') },
                    [pscustomobject]@{ Title = 'Driver update'; Severity = $null; Categories = @('Drivers') }
                )
            }
        }

        It 'warns by default and counts security updates' {
            $r = Get-ITUpdateStatus
            $r.status | Should -Be 'warning'
            $r.pending | Should -Be 3
            $r.security | Should -Be 1
        }

        It 'is critical with -SecurityIsCritical' {
            (Get-ITUpdateStatus -SecurityIsCritical).status | Should -Be 'critical'
        }

        It 'respects WarnCount' {
            (Get-ITUpdateStatus -WarnCount 5).status | Should -Be 'ok'
        }
    }

    It 'returns unknown (not a crash) when the COM query fails' {
        Mock -ModuleName ITToolkit Invoke-ITUpdateSearch { throw 'COM error 0x8024402C' }
        $r = Get-ITUpdateStatus
        $r.status | Should -Be 'unknown'
        $r.message | Should -Match '0x8024402C'
    }
}

Describe 'Get-ITRebootStatus' {
    It 'is ok when no flag is present' {
        Mock -ModuleName ITToolkit Test-Path { $false }
        Mock -ModuleName ITToolkit Get-ItemProperty { [pscustomobject]@{ Other = 1 } }
        $r = Get-ITRebootStatus
        $r.status | Should -Be 'ok'
        $r.reboot_required | Should -BeFalse
    }

    It 'detects the Windows Update RebootRequired key' {
        Mock -ModuleName ITToolkit Test-Path { $Path -like '*Auto Update\RebootRequired' }
        Mock -ModuleName ITToolkit Get-ItemProperty { $null }
        $r = Get-ITRebootStatus
        $r.status | Should -Be 'warning'
        $r.reasons | Should -Be @('WindowsUpdate')
    }

    It 'detects CBS and pending file renames together' {
        Mock -ModuleName ITToolkit Test-Path { $Path -like '*Component Based Servicing\RebootPending' }
        Mock -ModuleName ITToolkit Get-ItemProperty { [pscustomobject]@{ PendingFileRenameOperations = @('\??\C:\x', '') } }
        $r = Get-ITRebootStatus
        $r.reboot_required | Should -BeTrue
        $r.reasons | Should -Be @('ComponentBasedServicing', 'PendingFileRenameOperations')
    }
}

Describe 'Get-ITOverallStatus' {
    It 'maps <Statuses> to <Expected>/<Code>' -ForEach @(
        @{ Statuses = @('ok', 'ok'); Expected = 'ok'; Code = 0 },
        @{ Statuses = @('ok', 'unknown'); Expected = 'ok'; Code = 0 },
        @{ Statuses = @('ok', 'warning'); Expected = 'warning'; Code = 1 },
        @{ Statuses = @('warning', 'critical', 'ok'); Expected = 'critical'; Code = 2 }
    ) {
        $checks = $Statuses | ForEach-Object { [pscustomobject]@{ status = $_ } }
        $r = Get-ITOverallStatus -Check $checks
        $r.status | Should -Be $Expected
        $r.exit_code | Should -Be $Code
    }

    It 'handles an empty list' {
        (Get-ITOverallStatus -Check @()).exit_code | Should -Be 0
    }
}

Describe 'New-ITOnboardUser' {
    BeforeEach {
        Mock -ModuleName ITToolkit Get-LocalUser { $null }
        Mock -ModuleName ITToolkit Get-LocalGroup { [pscustomobject]@{ Name = $Name } }
        Mock -ModuleName ITToolkit New-LocalUser { [pscustomobject]@{ Name = $Name } }
        Mock -ModuleName ITToolkit Add-LocalGroupMember { }
        Mock -ModuleName ITToolkit Set-ITPasswordExpired { }
        Mock -ModuleName ITToolkit Set-ITFolderAcl { }
        Mock -ModuleName ITToolkit New-Item { }
        Mock -ModuleName ITToolkit Test-Path { $false }
    }

    It 'makes no changes with -WhatIf' {
        $r = New-ITOnboardUser -UserName 'jdoe' -Group 'Users', 'Remote Desktop Users' -WhatIf
        $r.Status | Should -Be 'WhatIf'
        $r.InitialPassword | Should -BeNullOrEmpty
        Should -Invoke -ModuleName ITToolkit New-LocalUser -Times 0 -Exactly
        Should -Invoke -ModuleName ITToolkit Add-LocalGroupMember -Times 0 -Exactly
        Should -Invoke -ModuleName ITToolkit New-Item -Times 0 -Exactly
        # ACL function is called but receives -WhatIf so it does nothing
        Should -Invoke -ModuleName ITToolkit Set-ITFolderAcl -Times 2 -Exactly -ParameterFilter { $WhatIf -eq $true }
    }

    It 'creates the user, groups, folders and ACLs' {
        $r = New-ITOnboardUser -UserName 'jdoe' -FullName 'Jane Doe' -Group 'Users', 'Remote Desktop Users' `
            -HomeRoot 'X:\Home' -ShareRoot 'X:\Shares' -Confirm:$false
        $r.Status | Should -Be 'Created'
        $r.Groups | Should -Be @('Users', 'Remote Desktop Users')
        $r.InitialPassword | Should -BeOfType ([System.Security.SecureString])
        $r.HomeFolder | Should -Be 'X:\Home\jdoe'
        $r.ShareFolder | Should -Be 'X:\Shares\jdoe'
        Should -Invoke -ModuleName ITToolkit New-LocalUser -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'jdoe' -and $FullName -eq 'Jane Doe' -and $Password.Length -eq 16
        }
        Should -Invoke -ModuleName ITToolkit Set-ITPasswordExpired -Times 1 -Exactly
        Should -Invoke -ModuleName ITToolkit Add-LocalGroupMember -Times 2 -Exactly
        Should -Invoke -ModuleName ITToolkit New-Item -Times 2 -Exactly
        Should -Invoke -ModuleName ITToolkit Set-ITFolderAcl -Times 2 -Exactly -ParameterFilter { $UserName -eq 'jdoe' }
    }

    It 'skips users that already exist' {
        Mock -ModuleName ITToolkit Get-LocalUser { [pscustomobject]@{ Name = 'jdoe' } }
        $r = New-ITOnboardUser -UserName 'jdoe' -Confirm:$false
        $r.Status | Should -Be 'Skipped'
        Should -Invoke -ModuleName ITToolkit New-LocalUser -Times 0 -Exactly
    }

    It 'fails when a group does not exist' {
        Mock -ModuleName ITToolkit Get-LocalGroup { $null }
        $r = New-ITOnboardUser -UserName 'jdoe' -Group 'NoSuchGroup' -Confirm:$false
        $r.Status | Should -Be 'Failed'
        $r.Message | Should -Match 'NoSuchGroup'
        Should -Invoke -ModuleName ITToolkit New-LocalUser -Times 0 -Exactly
    }

    It 'fails on an invalid name without touching the system' {
        $r = New-ITOnboardUser -UserName 'bad/name' -Confirm:$false
        $r.Status | Should -Be 'Failed'
        Should -Invoke -ModuleName ITToolkit Get-LocalUser -Times 0 -Exactly
    }

    It 'reports failure when account creation throws' {
        Mock -ModuleName ITToolkit New-LocalUser { throw 'The password does not meet the password policy requirements.' }
        $r = New-ITOnboardUser -UserName 'jdoe' -Confirm:$false
        $r.Status | Should -Be 'Failed'
        $r.Message | Should -Match 'password policy'
        Should -Invoke -ModuleName ITToolkit Add-LocalGroupMember -Times 0 -Exactly
    }
}

Describe 'Entry-point scripts' {
    It '<_> parses without errors' -ForEach @('New-OnboardUser.ps1', 'Get-SoftwareInventory.ps1', 'Test-SystemHealth.ps1', 'ITToolkit.psm1') {
        $tokens = $null; $errors = $null
        $path = Join-Path (Join-Path $PSScriptRoot '..') $_
        $null = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        $errors | Should -BeNullOrEmpty
    }

    It 'New-OnboardUser.ps1 supports -WhatIf' {
        $cmd = Get-Command (Join-Path (Join-Path $PSScriptRoot '..') 'New-OnboardUser.ps1')
        $cmd.Parameters.Keys | Should -Contain 'WhatIf'
        $cmd.Parameters.Keys | Should -Contain 'CsvPath'
    }
}
