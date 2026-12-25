#Requires -Version 5.1
<#
.SYNOPSIS
    Onboards one or more local Windows users.

.DESCRIPTION
    For each user:
      1. validates the account name and checks that it does not exist yet
      2. creates the local account with a cryptographically random password
         and forces a password change at next logon
      3. adds the account to the requested local groups
      4. creates a home folder and a share folder and restricts their ACLs to
         the user, Administrators and SYSTEM (inheritance disabled)

    Supports -WhatIf / -Confirm. Use -CsvPath for bulk onboarding.
    Must be run elevated (except with -WhatIf).

.PARAMETER UserName
    Local account name (max 20 characters).

.PARAMETER CsvPath
    CSV with columns: UserName, FullName, Groups  (Groups separated by ';').

.PARAMETER Group
    Local groups for single-user mode. Default: Users.

.PARAMETER CredentialOutputPath
    Optional CSV file that receives UserName,InitialPassword. Without it the
    initial password is shown once on screen. Protect or delete this file.

.EXAMPLE
    .\New-OnboardUser.ps1 -UserName jdoe -FullName 'Jane Doe' -Group Users -WhatIf

.EXAMPLE
    .\New-OnboardUser.ps1 -CsvPath .\examples\new_users.csv -CredentialOutputPath C:\secure\creds.csv
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'CredentialOutputPath',
    Justification = 'This is a file path, not a credential')]
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Single')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Single')]
    [string]$UserName,

    [Parameter(ParameterSetName = 'Single')]
    [string]$FullName = '',

    [Parameter(ParameterSetName = 'Single')]
    [string[]]$Group = @('Users'),

    [Parameter(Mandatory, ParameterSetName = 'Csv')]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CsvPath,

    [string]$HomeRoot = 'C:\Users\Home',
    [string]$ShareRoot = 'C:\Shares',

    [ValidateRange(12, 128)]
    [int]$PasswordLength = 16,

    [string]$CredentialOutputPath
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'ITToolkit.psm1') -Force

if (-not $WhatIfPreference) {
    $isAdmin = $false
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT) {
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        $isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    if (-not $isAdmin) {
        throw 'Run this script from an elevated PowerShell session (or use -WhatIf).'
    }
}

$requests = @()
if ($PSCmdlet.ParameterSetName -eq 'Csv') {
    foreach ($row in (Import-Csv -LiteralPath $CsvPath)) {
        $groups = @('Users')
        if ($row.PSObject.Properties['Groups'] -and $row.Groups) {
            $groups = @($row.Groups -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        $name = ''
        if ($row.PSObject.Properties['FullName']) { $name = $row.FullName }
        $requests += [pscustomobject]@{ UserName = $row.UserName; FullName = $name; Group = $groups }
    }
}
else {
    $requests += [pscustomobject]@{ UserName = $UserName; FullName = $FullName; Group = $Group }
}

$results = foreach ($r in $requests) {
    New-ITOnboardUser -UserName $r.UserName -FullName $r.FullName -Group $r.Group `
        -HomeRoot $HomeRoot -ShareRoot $ShareRoot -PasswordLength $PasswordLength `
        -WhatIf:$WhatIfPreference -Confirm:$false
}

foreach ($res in $results) {
    if ($res.InitialPassword) {
        $plain = ConvertFrom-ITSecureString -SecureString $res.InitialPassword
        if ($CredentialOutputPath) {
            [pscustomobject]@{ UserName = $res.UserName; InitialPassword = $plain } |
                Export-Csv -LiteralPath $CredentialOutputPath -NoTypeInformation -Append
        }
        else {
            Write-Information "Initial password for $($res.UserName): $plain (must be changed at next logon)" -InformationAction Continue
        }
        $plain = $null
    }
}

$results | Select-Object UserName, Status, @{ n = 'Groups'; e = { $_.Groups -join ';' } }, HomeFolder, ShareFolder, Message

if (@($results | Where-Object Status -eq 'Failed').Count -gt 0) { exit 1 }
