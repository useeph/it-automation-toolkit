#Requires -Version 5.1
<#
.SYNOPSIS
    Shared functions for the Windows scripts in this toolkit.
.DESCRIPTION
    The three entry-point scripts (New-OnboardUser.ps1, Get-SoftwareInventory.ps1,
    Test-SystemHealth.ps1) are thin wrappers around these functions. Everything that
    touches the OS goes through a small, mockable command (Get-ItemProperty,
    Get-CimInstance, Test-Path, New-LocalUser, Invoke-ITUpdateSearch, ...), so the
    logic can be unit tested with Pester on any platform.
    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
#>

Set-StrictMode -Version 2.0

# ------------------------------------------------------------------ passwords ---

function New-ITRandomPassword {
    <#
    .SYNOPSIS
        Generates a cryptographically random password and returns it as a SecureString.
    .DESCRIPTION
        Uses System.Security.Cryptography.RandomNumberGenerator (not Get-Random).
        The result always contains at least one upper case letter, lower case letter,
        digit and symbol. Ambiguous characters (0 O 1 l I) are excluded.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only creates an in-memory object; no system state changes')]
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param(
        [ValidateRange(12, 128)]
        [int]$Length = 16
    )

    $upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ'
    $lower = 'abcdefghijkmnopqrstuvwxyz'
    $digit = '23456789'
    $symbol = '!#%+=?@^_-'
    $all = $upper + $lower + $digit + $symbol

    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        # Uniform random integer in [0, Max) using rejection sampling (no modulo bias)
        $nextIndex = {
            param([int]$Max)
            $buffer = New-Object byte[] 4
            $range = [uint32]::MaxValue - ([uint32]::MaxValue % [uint32]$Max)
            do {
                $rng.GetBytes($buffer)
                $value = [BitConverter]::ToUInt32($buffer, 0)
            } while ($value -ge $range)
            [int]($value % [uint32]$Max)
        }

        $chars = New-Object System.Collections.Generic.List[char]
        foreach ($set in @($upper, $lower, $digit, $symbol)) {
            $chars.Add($set[(& $nextIndex $set.Length)])
        }
        while ($chars.Count -lt $Length) { $chars.Add($all[(& $nextIndex $all.Length)]) }

        # Fisher-Yates shuffle so the guaranteed characters are not always first
        for ($i = $chars.Count - 1; $i -gt 0; $i--) {
            $j = & $nextIndex ($i + 1)
            $tmp = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $tmp
        }

        $secure = New-Object System.Security.SecureString
        foreach ($c in $chars) { $secure.AppendChar($c) }
        $secure.MakeReadOnly()
        return $secure
    }
    finally {
        $rng.Dispose()
    }
}

function ConvertFrom-ITSecureString {
    <#
    .SYNOPSIS
        Returns the plain text of a SecureString (used once, to hand the initial password to the admin).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [System.Security.SecureString]$SecureString
    )
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

# ----------------------------------------------------------------- onboarding ---

function Test-ITUserName {
    <#
    .SYNOPSIS
        Validates a local account name (Windows rules: max 20 chars, no reserved characters).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$UserName)

    if ([string]::IsNullOrWhiteSpace($UserName)) { return $false }
    if ($UserName.Length -gt 20) { return $false }
    if ($UserName -match '["/\\\[\]:;|=,+*?<>@]') { return $false }
    if ($UserName -match '^\.+$' -or $UserName.EndsWith('.')) { return $false }
    return $true
}

function Set-ITFolderAcl {
    <#
    .SYNOPSIS
        Replaces the ACL of a folder: inheritance off, FullControl for the user,
        Administrators and SYSTEM only.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$UserName
    )

    if (-not $PSCmdlet.ShouldProcess($Path, "Restrict ACL to $UserName, Administrators, SYSTEM")) { return }

    $acl = Get-Acl -Path $Path
    $acl.SetAccessRuleProtection($true, $false)   # disable inheritance, drop inherited rules
    foreach ($rule in @($acl.Access)) { [void]$acl.RemoveAccessRule($rule) }

    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $full = [System.Security.AccessControl.FileSystemRights]::FullControl

    # Well-known SIDs so this works on non-English Windows too
    $identities = @(
        (New-Object System.Security.Principal.NTAccount("$env:COMPUTERNAME\$UserName")),
        (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')),  # Administrators
        (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18'))       # SYSTEM
    )
    foreach ($id in $identities) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($id, $full, $inherit, $propagation, $allow)
        $acl.AddAccessRule($rule)
    }
    Set-Acl -Path $Path -AclObject $acl
}

function Set-ITPasswordExpired {
    <#
    .SYNOPSIS
        Forces "user must change password at next logon" for a local account (ADSI WinNT provider).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$UserName)

    if ($PSCmdlet.ShouldProcess($UserName, 'Require password change at next logon')) {
        $user = [ADSI]"WinNT://$env:COMPUTERNAME/$UserName,user"
        $user.PasswordExpired = 1
        $user.SetInfo()
    }
}

function New-ITOnboardUser {
    <#
    .SYNOPSIS
        Creates one local user, adds it to groups and creates home/share folders with ACLs.
    .OUTPUTS
        PSCustomObject describing what was (or would be) done.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '',
        Justification = 'PasswordLength is an integer; the password itself is generated internally as a SecureString')]
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$UserName,
        [string]$FullName = '',
        [string]$Description = 'Created by New-OnboardUser.ps1',
        [string[]]$Group = @('Users'),
        [string]$HomeRoot = 'C:\Users\Home',
        [string]$ShareRoot = 'C:\Shares',
        [ValidateRange(12, 128)][int]$PasswordLength = 16
    )

    $result = [ordered]@{
        UserName        = $UserName
        Status          = 'Pending'
        Groups          = @()
        # plain string join: Join-Path would require the drive to exist (breaks -WhatIf/tests)
        HomeFolder      = ('{0}\{1}' -f $HomeRoot.TrimEnd([char]'\', [char]'/'), $UserName)
        ShareFolder     = ('{0}\{1}' -f $ShareRoot.TrimEnd([char]'\', [char]'/'), $UserName)
        InitialPassword = $null
        Message         = ''
    }

    if (-not (Test-ITUserName -UserName $UserName)) {
        $result.Status = 'Failed'
        $result.Message = "Invalid user name '$UserName'"
        return [pscustomobject]$result
    }

    if (Get-LocalUser -Name $UserName -ErrorAction SilentlyContinue) {
        $result.Status = 'Skipped'
        $result.Message = 'User already exists'
        return [pscustomobject]$result
    }

    foreach ($g in $Group) {
        if (-not (Get-LocalGroup -Name $g -ErrorAction SilentlyContinue)) {
            $result.Status = 'Failed'
            $result.Message = "Local group '$g' does not exist"
            return [pscustomobject]$result
        }
    }

    try {
        if ($PSCmdlet.ShouldProcess($UserName, 'Create local user')) {
            $password = New-ITRandomPassword -Length $PasswordLength
            $null = New-LocalUser -Name $UserName -Password $password -FullName $FullName `
                -Description $Description -PasswordNeverExpires:$false -ErrorAction Stop
            Set-ITPasswordExpired -UserName $UserName -Confirm:$false
            $result.InitialPassword = $password
        }

        foreach ($g in $Group) {
            if ($PSCmdlet.ShouldProcess("$UserName -> $g", 'Add to local group')) {
                Add-LocalGroupMember -Group $g -Member $UserName -ErrorAction Stop
                $result.Groups += $g
            }
        }

        foreach ($folder in @($result.HomeFolder, $result.ShareFolder)) {
            if ($PSCmdlet.ShouldProcess($folder, 'Create folder')) {
                if (-not (Test-Path -LiteralPath $folder)) {
                    $null = New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop
                }
            }
            # Set-ITFolderAcl does its own ShouldProcess; pass WhatIf through explicitly
            # because preference variables do not cross module boundaries reliably.
            Set-ITFolderAcl -Path $folder -UserName $UserName -WhatIf:$WhatIfPreference -Confirm:$false
        }

        if ($WhatIfPreference) {
            $result.Status = 'WhatIf'
            $result.Message = 'No changes made (-WhatIf)'
        }
        else {
            $result.Status = 'Created'
            $result.Message = 'User created; password change required at next logon'
        }
    }
    catch {
        $result.Status = 'Failed'
        $result.Message = $_.Exception.Message
    }

    return [pscustomobject]$result
}

# ------------------------------------------------------------------ inventory ---

function Get-ITUninstallRegistryPath {
    <#
    .SYNOPSIS
        Returns the uninstall registry paths to scan, tagged with architecture and scope.
    #>
    [CmdletBinding()]
    param([switch]$IncludeCurrentUser)

    $paths = @(
        [pscustomobject]@{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'; Architecture = 'x64'; Scope = 'Machine' },
        [pscustomobject]@{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'; Architecture = 'x86'; Scope = 'Machine' }
    )
    if ($IncludeCurrentUser) {
        $paths += [pscustomobject]@{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'; Architecture = 'User'; Scope = 'CurrentUser' }
    }
    return $paths
}

function ConvertTo-ITInstallDate {
    <#
    .SYNOPSIS
        Converts the registry InstallDate (yyyyMMdd string) to yyyy-MM-dd, or $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    $text = "$Value".Trim()
    $parsed = [datetime]::MinValue
    if ($text -match '^\d{8}$' -and
        [datetime]::TryParseExact($text, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $parsed.ToString('yyyy-MM-dd')
    }
    return $null
}

function Get-ITPropertyValue {
    # StrictMode-safe property access for registry objects that may lack a value
    param([object]$InputObject, [string]$Name)
    $p = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function Get-ITSoftwareInventory {
    <#
    .SYNOPSIS
        Reads installed software from the 64-bit and 32-bit (WOW6432Node) uninstall keys.
    .DESCRIPTION
        Skips entries without DisplayName, system components (SystemComponent=1) and
        Windows updates/patches (entries with ParentKeyName or ReleaseType Update/Hotfix).
        Duplicates (same name+version+architecture) are removed.
    #>
    [CmdletBinding()]
    param([switch]$IncludeCurrentUser)

    $seen = @{}
    $items = New-Object System.Collections.Generic.List[object]

    foreach ($source in (Get-ITUninstallRegistryPath -IncludeCurrentUser:$IncludeCurrentUser)) {
        $entries = @(Get-ItemProperty -Path $source.Path -ErrorAction SilentlyContinue)
        foreach ($e in $entries) {
            $name = Get-ITPropertyValue $e 'DisplayName'
            if ([string]::IsNullOrWhiteSpace($name)) { continue }
            if ((Get-ITPropertyValue $e 'SystemComponent') -eq 1) { continue }
            if (Get-ITPropertyValue $e 'ParentKeyName') { continue }
            if ((Get-ITPropertyValue $e 'ReleaseType') -in @('Update', 'Hotfix', 'Security Update')) { continue }

            $version = Get-ITPropertyValue $e 'DisplayVersion'
            $key = '{0}|{1}|{2}' -f $name.Trim(), $version, $source.Architecture
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true

            $items.Add([pscustomobject][ordered]@{
                    Name         = $name.Trim()
                    Version      = $version
                    Publisher    = Get-ITPropertyValue $e 'Publisher'
                    InstallDate  = ConvertTo-ITInstallDate (Get-ITPropertyValue $e 'InstallDate')
                    Architecture = $source.Architecture
                    Scope        = $source.Scope
                    RegistryKey  = Get-ITPropertyValue $e 'PSChildName'
                })
        }
    }
    return $items | Sort-Object -Property Name, Version
}

# --------------------------------------------------------------------- health ---

function Get-ITDiskStatus {
    <#
    .SYNOPSIS
        Evaluates free space on local fixed disks (DriveType=3) against thresholds.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(0, 100)][int]$WarnFreePercent = 20,
        [ValidateRange(0, 100)][int]$CritFreePercent = 10
    )

    $disks = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)
    foreach ($d in $disks) {
        if (-not $d.Size -or $d.Size -eq 0) { continue }
        $freePct = [math]::Round(($d.FreeSpace / $d.Size) * 100, 1)
        $status = 'ok'
        if ($freePct -le $CritFreePercent) { $status = 'critical' }
        elseif ($freePct -le $WarnFreePercent) { $status = 'warning' }
        [pscustomobject][ordered]@{
            name     = "disk:$($d.DeviceID)"
            status   = $status
            message  = '{0} has {1}% free ({2:N1} GB of {3:N1} GB)' -f $d.DeviceID, $freePct, ($d.FreeSpace / 1GB), ($d.Size / 1GB)
            free_pct = $freePct
            free_gb  = [math]::Round($d.FreeSpace / 1GB, 2)
            size_gb  = [math]::Round($d.Size / 1GB, 2)
        }
    }
}

function Invoke-ITUpdateSearch {
    <#
    .SYNOPSIS
        Queries the Windows Update Agent COM API for applicable, not-installed updates.
        Wrapped in its own function so tests can mock it.
    #>
    [CmdletBinding()]
    param([string]$Criteria = "IsInstalled=0 and Type='Software' and IsHidden=0")

    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $searcher.Online = $false   # use the cached scan result; avoids a long online scan
    $result = $searcher.Search($Criteria)
    foreach ($u in $result.Updates) {
        $categories = @($u.Categories | ForEach-Object { $_.Name })
        [pscustomobject]@{
            Title      = $u.Title
            Severity   = $u.MsrcSeverity
            Categories = $categories
        }
    }
}

function Get-ITUpdateStatus {
    <#
    .SYNOPSIS
        Summarises pending updates. Security/critical updates make the check critical
        when -SecurityIsCritical is set; otherwise any pending update is a warning.
    #>
    [CmdletBinding()]
    param(
        [int]$WarnCount = 1,
        [switch]$SecurityIsCritical
    )

    try {
        $updates = @(Invoke-ITUpdateSearch -ErrorAction Stop)
    }
    catch {
        return [pscustomobject][ordered]@{
            name     = 'updates'
            status   = 'unknown'
            message  = "Windows Update query failed: $($_.Exception.Message)"
            pending  = $null
            security = $null
        }
    }

    $security = @($updates | Where-Object {
            $_.Severity -in @('Critical', 'Important') -or ($_.Categories -contains 'Security Updates')
        }).Count
    $status = 'ok'
    if ($SecurityIsCritical -and $security -gt 0) { $status = 'critical' }
    elseif ($WarnCount -gt 0 -and $updates.Count -ge $WarnCount) { $status = 'warning' }

    [pscustomobject][ordered]@{
        name     = 'updates'
        status   = $status
        message  = '{0} pending update(s), {1} security/critical' -f $updates.Count, $security
        pending  = $updates.Count
        security = $security
        titles   = @($updates | Select-Object -First 20 -ExpandProperty Title)
    }
}

function Get-ITRebootStatus {
    <#
    .SYNOPSIS
        Checks the standard reboot-pending indicators.
    #>
    [CmdletBinding()]
    param()

    $reasons = New-Object System.Collections.Generic.List[string]
    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
        $reasons.Add('ComponentBasedServicing')
    }
    if (Test-Path -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
        $reasons.Add('WindowsUpdate')
    }
    $sm = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -ErrorAction SilentlyContinue
    if ($sm -and (Get-ITPropertyValue $sm 'PendingFileRenameOperations')) {
        $reasons.Add('PendingFileRenameOperations')
    }

    $required = $reasons.Count -gt 0
    $message = 'No reboot pending'
    $status = 'ok'
    if ($required) {
        $status = 'warning'
        $message = 'Reboot pending: ' + ($reasons -join ', ')
    }
    [pscustomobject][ordered]@{
        name            = 'reboot'
        status          = $status
        message         = $message
        reboot_required = $required
        reasons         = @($reasons)
    }
}

function Get-ITOverallStatus {
    <#
    .SYNOPSIS
        Reduces a list of check results to an overall status and exit code
        (0 ok, 1 warning, 2 critical). 'unknown' does not fail the run.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check)

    $rank = @{ ok = 0; unknown = 0; warning = 1; critical = 2 }
    $worst = 0
    foreach ($c in $Check) {
        $r = $rank[[string]$c.status]
        if ($null -eq $r) { $r = 0 }
        if ($r -gt $worst) { $worst = $r }
    }
    $names = @{ 0 = 'ok'; 1 = 'warning'; 2 = 'critical' }
    [pscustomobject]@{ status = $names[$worst]; exit_code = $worst }
}

Export-ModuleMember -Function New-ITRandomPassword, ConvertFrom-ITSecureString, Test-ITUserName,
Set-ITFolderAcl, Set-ITPasswordExpired, New-ITOnboardUser, Get-ITUninstallRegistryPath,
ConvertTo-ITInstallDate, Get-ITSoftwareInventory, Get-ITDiskStatus, Invoke-ITUpdateSearch,
Get-ITUpdateStatus, Get-ITRebootStatus, Get-ITOverallStatus
