#Requires -Version 5.1
<#
.SYNOPSIS
    Runs PSScriptAnalyzer and the Pester suite for windows/. Used locally and in CI.
.EXAMPLE
    docker run --rm -v "${PWD}:/src" -w /src mcr.microsoft.com/powershell pwsh -File windows/tests/Invoke-Tests.ps1
#>
[CmdletBinding()]
param(
    [switch]$SkipAnalyzer,
    [string]$ResultPath
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

if (-not (Get-Module -ListAvailable Pester | Where-Object { $_.Version -ge [version]'5.5.0' -and $_.Version.Major -eq 5 })) {
    Write-Output 'Installing Pester 5...'
    Install-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope CurrentUser -Force -SkipPublisherCheck
}
if (-not $SkipAnalyzer -and -not (Get-Module -ListAvailable PSScriptAnalyzer)) {
    Write-Output 'Installing PSScriptAnalyzer...'
    Install-Module PSScriptAnalyzer -Scope CurrentUser -Force
}

$failed = $false

if (-not $SkipAnalyzer) {
    Import-Module PSScriptAnalyzer
    $findings = @(Invoke-ScriptAnalyzer -Path $root -Recurse -Settings (Join-Path $root 'PSScriptAnalyzerSettings.psd1'))
    if ($findings.Count -gt 0) {
        $findings | Format-Table -AutoSize RuleName, Severity, ScriptName, Line, Message | Out-String -Width 200 | Write-Output
        $failed = $true
    }
    else {
        Write-Output 'PSScriptAnalyzer: no findings'
    }
}

Import-Module Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99
$config = New-PesterConfiguration
$config.Run.Path = $PSScriptRoot
$config.Run.PassThru = $true
$config.Output.Verbosity = 'Detailed'
if ($ResultPath) {
    $config.TestResult.Enabled = $true
    $config.TestResult.OutputPath = $ResultPath
}
$result = Invoke-Pester -Configuration $config
if ($result.FailedCount -gt 0) { $failed = $true }

Write-Output ("PowerShell {0} on {1}: Pester passed {2}, failed {3}" -f $PSVersionTable.PSVersion,
    [System.Environment]::OSVersion.Platform, $result.PassedCount, $result.FailedCount)
if ($failed) { exit 1 }
